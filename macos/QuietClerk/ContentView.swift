import SwiftUI
import AppKit
import FinderCoreFFI

struct ContentView: View {
    @EnvironmentObject private var bookmarkStore: BookmarkStore
    @EnvironmentObject private var coverageSettings: ContentCoverageSettings
    @EnvironmentObject private var purchaseManager: PurchaseManager
    @EnvironmentObject private var indexCoordinator: IndexCoordinator
    @EnvironmentObject private var quickFilters: QuickFilterStore
    @StateObject private var searchViewModel: SearchViewModel
    @StateObject private var cloudResidency = CloudResidency()
    @StateObject private var cloudDownloads = CloudDownloads()

    init(indexCoordinator: IndexCoordinator) {
        _searchViewModel = StateObject(wrappedValue: SearchViewModel(indexCoordinator: indexCoordinator))
    }

    /// The window this view is in, for previews and the share menu.
    @State private var hostWindow = HostWindow()
    @FocusState private var searchFieldIsFocused: Bool
    /// Space previews the selected file only while the results list has keyboard focus.
    @FocusState private var resultsAreFocused: Bool
    @State private var selectedResultPath: String?
    /// The row to select when the results next change, instead of the first one.
    @State private var nextSelection: String?
    // A new window starts with the default sort from Settings, before its first search.
    @State private var sortBy = SortOption.savedDefault
    @State private var sortOrder: SortOrder = SortOption.savedDefault.isDateSort ? .reverse : .forward
    @State private var showFirstRunGuide = false
    @State private var showInfoModal = false
    @State private var showHelpTopic: HelpTopic?
    @State private var showAboutWindow = false
    @State private var pendingRemoval: PendingRemoval?
    /// A folder that couldn't be saved; shown in an alert.
    @State private var addFolderError: String?
    /// An unavailable folder that couldn't be reconnected; shown in an alert.
    @State private var reconnectError: String?
    /// A first-run folder that couldn't be saved; shown once the guide has closed.
    @State private var pendingFirstRunError: String?
    @AppStorage("leftPane.sourcesExpanded") private var sourcesExpanded = true

    struct PendingRemoval: Identifiable {
        let id: String
        let name: String
        let path: String
    }

    enum SortColumn {
        case name, size, date, score
    }

    enum SortOrder {
        case forward, reverse
    }


    var body: some View {
        ZStack {
            mainContent
                .blur(radius: shouldShowPaywall ? 4 : 0)
                .disabled(shouldShowPaywall)

            if !purchaseManager.isReady {
                Color.black.opacity(0.25).ignoresSafeArea()
                ProgressView("Preparing purchases…")
                    .padding(24)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(.regularMaterial)
                    )
                    .shadow(radius: 12)
            } else if shouldShowPaywall {
                Color.black.opacity(0.35).ignoresSafeArea()
                SubscriptionPaywallView()
                    .environmentObject(purchaseManager)
            }
        }
        .task {
            await purchaseManager.start()
        }
    }

    private var shouldShowPaywall: Bool {
        purchaseManager.isReady && !purchaseManager.subscriptionActive
    }

    private var mainContent: some View {
        HStack(spacing: 24) {
            leftPane
            Divider()
            rightPane
        }
        .padding(24)
        .frame(minWidth: 900, minHeight: 560)
        .background(HostWindowReader(host: hostWindow))
        .onAppear {
            NSLog("[ContentView] onAppear - bookmarks: %d", bookmarkStore.bookmarks.count)
            searchFieldIsFocused = true
            indexCoordinator.applySamplingPolicy(coverageSettings.samplingPolicy)
            indexCoordinator.requestIncrementalIndexIfNeeded(roots: bookmarkStore.allBookmarkURLs)

            // Show first-run guide if this is the first time
            let firstRunCompleted = UserDefaults.standard.bool(forKey: "firstRunCompleted")
            NSLog("[ContentView] firstRunCompleted: %d", firstRunCompleted)
            if !firstRunCompleted {
                showFirstRunGuide = true
            }
        }
        .sheet(isPresented: $showFirstRunGuide, onDismiss: {
            if let error = pendingFirstRunError {
                pendingFirstRunError = nil
                addFolderError = error
            }
        }) {
            FirstRunGuideView(isPresented: $showFirstRunGuide, onAddFailed: { pendingFirstRunError = $0 })
                .environmentObject(bookmarkStore)
        }
        .alert("Couldn't add this folder", isPresented: Binding(
            get: { addFolderError != nil },
            set: { if !$0 { addFolderError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(addFolderError ?? "")
        }
        .alert("Couldn't reconnect this folder", isPresented: Binding(
            get: { reconnectError != nil },
            set: { if !$0 { reconnectError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(reconnectError ?? "")
        }
        .onChange(of: searchViewModelResults) { _, hits in
            selectedResultPath = nextSelection ?? hits.first?.path
            nextSelection = nil
        }
        // A new search checks its results' cloud status afresh. Every transition is received
        // (an onChange could merge two searches that start within one update).
        .onReceive(searchViewModel.$isSearching) { isSearching in
            if isSearching { cloudResidency.forgetAll() }
        }
        .onChange(of: coverageSettings.samplingPolicy) { _, policy in
            indexCoordinator.applySamplingPolicy(policy)
        }
        .onChange(of: bookmarkStore.bookmarks) {
            indexCoordinator.requestIncrementalIndexIfNeeded(roots: bookmarkStore.allBookmarkURLs)
        }
        // Sent synchronously by BookmarkStore.add, so the run starts before the onChange above
        // fires; that request then finds a run in progress and does nothing.
        .onReceive(bookmarkStore.locationsAdded) { added in
            indexCoordinator.indexAfterLocationsAdded(roots: bookmarkStore.allBookmarkURLs, added: [added])
        }
        .sheet(item: $pendingRemoval) { removal in
            RemoveLocationSheet(
                name: removal.name,
                path: removal.path,
                onCancel: { pendingRemoval = nil },
                onRemove: { eraseNow in confirmRemoval(removal, eraseNow: eraseNow) })
        }
        .sheet(isPresented: $showInfoModal) {
            InfoModalView(indexCoordinator: indexCoordinator)
        }
        .sheet(item: $showHelpTopic) { topic in
            HelpTopicView(topic: topic)
        }
        .sheet(isPresented: $showAboutWindow) {
            InfoModalView(indexCoordinator: indexCoordinator)
        }
        .focusedValue(\.quickLookAction, quickLookFocusedAction)
        .focusedValue(\.fileOpenAction, fileOpenFocusedAction)
        .focusedValue(\.showHelpTopic, $showHelpTopic)
        .focusedValue(\.showAbout, $showAboutWindow)
    }

    private var leftPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerSection
                sourcesSection
                Divider()
                quickFiltersSection
                fileTypesSection
            }
            .frame(width: 380, alignment: .leading)
            // Room for a scroll bar that is always shown.
            .padding(.trailing, 16)
        }
        .frame(width: 396)
    }

    private var rightPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            searchControlsSection
            resultsListSection
            actionButtons
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var headerSection: some View {
        HStack(spacing: 12) {
            // Search dog mascot
            ZStack {
                if searchViewModel.isSearching {
                    // Digging animation
                    Image("MascotSearching")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 50, height: 50)
                        .rotationEffect(.degrees(digAngle))
                } else if !searchViewModel.results.isEmpty {
                    // Found results - holding bone
                    Image("MascotFound")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 50, height: 50)
                } else {
                    // Idle
                    Image("MascotIdle")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 50, height: 50)
                }
            }
            .onAppear {
                if searchViewModel.isSearching {
                    startDigAnimation()
                }
            }
            .onChange(of: searchViewModel.isSearching) { _, isSearching in
                if isSearching {
                    startDigAnimation()
                } else {
                    digTimer?.invalidate()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("QuietClerk")
                        .font(.title.bold())
                        .foregroundStyle(.primary)

                    Button(action: { showInfoModal = true }) {
                        Image(systemName: "info.circle")
                            .font(.title3)
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("About indexing and search")
                }

                Text(dogStatusMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .animation(.easeInOut(duration: 0.3), value: dogStatusMessage)
            }

            Spacer()
        }
    }

    @State private var digAngle: Double = 0
    @State private var digTimer: Timer?

    private func startDigAnimation() {
        digTimer?.invalidate()
        digTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { _ in
            withAnimation(.easeInOut(duration: 0.15)) {
                digAngle = digAngle == 0 ? 25 : (digAngle == 25 ? -25 : 0)
            }
        }
    }

    private var dogStatusMessage: String {
        if searchViewModel.isSearching {
            return "Digging for files..."
        } else if !searchViewModel.results.isEmpty {
            return "Found \(searchViewModel.results.count) file\(searchViewModel.results.count == 1 ? "" : "s")!"
        } else if searchViewModel.hasSearch {
            return "No matches found"
        } else {
            return "Ready to search"
        }
    }

    /// Every saved folder, once: a checkbox (search this folder), its name and path, and the
    /// trash button. Indexing always covers every saved folder; the checkbox only filters searches.
    private var sourceRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            if bookmarkStore.isReadOnly {
                Text("The folder list couldn't be read, so it can't be changed. Quit and reopen QuietClerk; if this persists, contact support.")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if bookmarkStore.bookmarks.isEmpty && bookmarkStore.unavailable.isEmpty {
                Text("Add a folder to begin indexing.")
                    .foregroundStyle(.secondary)
            }
            ForEach(bookmarkStore.bookmarks) { bookmark in
                HStack(alignment: .top) {
                    Toggle(isOn: binding(for: bookmark)) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(bookmark.url.lastPathComponent)
                            Text(bookmark.url.path)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                    .disabled(bookmarkStore.isReadOnly)
                    .help(bookmark.url.path)
                    Spacer()
                    removeButton(id: bookmark.id, name: bookmark.url.lastPathComponent, path: bookmark.url.path)
                }
                .contextMenu {
                    Button("Remove…", role: .destructive) {
                        pendingRemoval = PendingRemoval(
                            id: bookmark.id, name: bookmark.url.lastPathComponent, path: bookmark.url.path)
                    }
                    .disabled(bookmarkStore.isReadOnly)
                }
            }
            ForEach(bookmarkStore.unavailable) { missing in
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text("\(missing.name) (unavailable)")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(unavailableHelp(missing))
                    Spacer()
                    Button("Reconnect…") { reconnect(missing) }
                        .controlSize(.small)
                        .disabled(bookmarkStore.isReadOnly)
                        .help("Choose the folder again to restore access")
                    removeButton(id: missing.id, name: missing.name, path: missing.displayPath)
                }
            }
        }
    }

    /// The saved folders and the indexing controls in one collapsible section. Always open while
    /// no folder is saved or the list can't be read, so Add Folder… and the error stay visible.
    /// The status line stays visible when collapsed.
    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(isExpanded: Binding(
                get: { sourcesExpanded || bookmarkStore.bookmarks.isEmpty || bookmarkStore.isReadOnly },
                // While forced open, a click must not save "collapsed" for later.
                set: { if !bookmarkStore.bookmarks.isEmpty && !bookmarkStore.isReadOnly { sourcesExpanded = $0 } }
            )) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("QuietClerk indexes every folder here. Untick one to leave it out of searches.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if !bookmarkStore.bookmarks.isEmpty {
                            Button("All") {
                                bookmarkStore.setAllEnabled(true)
                                runFilteredSearch()
                            }
                            Button("None") {
                                bookmarkStore.setAllEnabled(false)
                                runFilteredSearch()
                            }
                        }
                    }
                    .disabled(bookmarkStore.isReadOnly)
                    sourceRows
                    indexingButtons
                }
                .padding(.top, 4)
            } label: {
                Text("Sources")
                    .font(.headline)
            }
            Text(statusSummary)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var indexingButtons: some View {
        HStack {
            Button("Add Folder…", action: showPicker)
                .disabled(bookmarkStore.isReadOnly)
            Button(indexCoordinator.isIndexing ? "Cancel" : "Update Index", action: toggleIndexing)
                .disabled(bookmarkStore.bookmarks.isEmpty)
                .help("Scan saved folders for new or changed files")
            Button("Rebuild Index") {
                indexCoordinator.rebuildIndex(roots: bookmarkStore.allBookmarkURLs)
            }
                .help("Erase and recreate the entire search index")
                .disabled(bookmarkStore.bookmarks.isEmpty)
            Spacer()
        }
    }

    private var quickFiltersSection: some View {
        QuickFiltersSection(
            currentQuery: searchViewModel.query,
            currentScope: searchViewModel.scope,
            currentExtensions: searchViewModel.extensions,
            onApply: applyQuickFilter)
    }

    private var fileTypesSection: some View {
        FileTypesSection(
            available: QuickFilters.availableExtensions(
                filters: quickFilters.filters, ticked: searchViewModel.extensions),
            ticked: Binding(
                get: { searchViewModel.extensions },
                set: { ticked in
                    searchViewModel.extensions = ticked
                    runFilteredSearch()
                }))
    }

    /// Runs a quick filter: it ticks its file types, and sets the search box and scope when it has
    /// them. The sort stays: file types alone come newest first under Relevance, and words added
    /// afterwards are ranked.
    private func applyQuickFilter(_ filter: QuickFilter) {
        let next = QuickFilters.applying(
            filter, words: searchViewModel.query, ticked: searchViewModel.extensions,
            scope: QuickFilter.Scope(searchViewModel.scope))
        searchViewModel.query = next.words
        searchViewModel.extensions = next.ticked
        searchViewModel.scope = next.scope.finderScope
        runFilteredSearch()
    }

    private var searchControlsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("Search…", text: $searchViewModel.query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFieldIsFocused)
                    .onSubmit { runFilteredSearch() }
                    // On to the results, where the arrow keys move and Space previews.
                    .onKeyPress(keys: [.downArrow], phases: .down) { press in
                        guard isPlain(press), !searchViewModelResults.isEmpty else { return .ignored }
                        if selectedHit == nil { selectedResultPath = sortedResults.first?.path }
                        resultsAreFocused = true
                        return .handled
                    }
                Button("Search") { runFilteredSearch() }
                Button("Clear") { searchViewModel.clear() }
                    .disabled(searchViewModel.query.isEmpty && searchViewModel.extensions.isEmpty)
                Button { showHelpTopic = .searchSyntax } label: {
                    Image(systemName: "info.circle")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("Search syntax and tips")
                .accessibilityLabel("Search syntax and tips")
            }

            Picker("Scope", selection: $searchViewModel.scope) {
                Text("Name").tag(FinderCore.Scope.name)
                Text("Content").tag(FinderCore.Scope.content)
                Text("Both").tag(FinderCore.Scope.both)
            }
            .pickerStyle(.segmented)
            .onChange(of: searchViewModel.scope) {
                runFilteredSearch()
            }

            Picker("Sort", selection: Binding(
                get: { sortBy },
                set: { option in
                    applySort(option)
                    runFilteredSearch()
                }
            )) {
                ForEach(SortOption.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 8) {
                Text(resultSummary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if searchViewModel.isSearching {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                if searchViewModel.hasSearch {
                    Text("↩ Open • ␣ Quick Look • ⌘R Show in Finder")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var resultsListSection: some View {
        VStack(spacing: 0) {
            // Column headers
            if !searchViewModelResults.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "doc")
                        .frame(width: 20)
                        .opacity(0) // Spacer for icon column

                    sortableHeader(title: "Name", column: .name)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    sortableHeader(title: "Size", column: .size)
                        .frame(width: 70, alignment: .trailing)

                    sortableHeader(title: displayedDate.title, column: .date)
                        .frame(width: 90, alignment: .trailing)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
                .background(Color(nsColor: .windowBackgroundColor).opacity(0.5))
                .overlay(alignment: .bottom) {
                    Divider()
                }
            }

            List(selection: $selectedResultPath) {
                ForEach(sortedResults, id: \.path) { hit in
                    ResultRow(
                        hit: hit, dateKind: displayedDate,
                        isCloudPlaceholder: cloudResidency.isCloudOnly(path: hit.path, bookmarkStore: bookmarkStore),
                        isDownloading: cloudDownloads.inProgress.contains(hit.path))
                        .contentShape(Rectangle())
                }
            }
            .listStyle(.inset)
            .focused($resultsAreFocused)
            // Built for the clicked row when the menu opens, whichever row is selected. The list does
            // its own clicks: a tap gesture on the rows keeps right-clicks from reaching it, and
            // holds up selection while it waits for a second click.
            .contextMenu(forSelectionType: String.self) { paths in
                if let path = paths.first, paths.count == 1 { fileMenu(for: path) }
            } primaryAction: { paths in
                // A double-click.
                guard let path = paths.first, paths.count == 1 else { return }
                selectedResultPath = path
                openFile(at: path)
            }
            // The only owner of plain Space and Return: a menu or button shortcut would also fire
            // outside the list. Holding a key does nothing more.
            .onKeyPress(keys: [.space, .return], phases: [.down, .repeat]) { press in
                guard isPlain(press), selectedHit != nil else { return .ignored }
                guard press.phase == .down else { return .handled }
                if press.key == .space { quickLookSelected() } else { openSelectedFile() }
                return .handled
            }
        }
        .frame(minHeight: 280)
    }

    private func sortableHeader(title: String, column: SortColumn) -> some View {
        Button(action: {
            if column == .date {
                dateHeaderClicked()
            } else if currentSortColumn == column {
                sortOrder = sortOrder == .forward ? .reverse : .forward
            } else {
                currentSortColumn = column
                sortOrder = .forward
            }
        }) {
            HStack(spacing: 2) {
                Text(title)
                    .font(.caption)
                    .fontWeight(.semibold)
                if currentSortColumn == column {
                    Image(systemName: sortOrder == .forward ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8))
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(currentSortColumn == column ? .primary : .secondary)
        .help(column != .date ? "Sort the results shown"
            : sortBy == .lastOpened
                ? "Sort the \(SortOption.lastOpenedCandidates.formatted()) best matches by this date"
                : "Sort all matches by this date")
    }

    @State private var currentSortColumn: SortColumn = SortOption.savedDefault.isDateSort ? .date : .score

    /// The date the date column shows and sorts by.
    private var displayedDate: SortOption { sortBy == .relevance ? .modified : sortBy }

    /// The one place the sort changes, so the column order always
    /// matches: the index's order for relevance, newest first for a date sort.
    private func applySort(_ option: SortOption) {
        sortBy = option
        searchViewModel.sort = option
        searchViewModel.ascending = false
        currentSortColumn = option.isDateSort ? .date : .score
        sortOrder = option.isDateSort ? .reverse : .forward
    }

    /// Date order always comes from the index, across every match, never from re-sorting the
    /// capped results: in Relevance it switches to the Modified sort; in a date sort it flips the
    /// direction and searches again.
    private func dateHeaderClicked() {
        if sortBy == .relevance {
            applySort(.modified)
        } else if currentSortColumn == .date {
            searchViewModel.ascending.toggle()
        }
        currentSortColumn = .date
        sortOrder = searchViewModel.ascending ? .forward : .reverse
        runFilteredSearch()
    }

    /// Results in the order shown. Relevance and date orders come from the search itself; Name and
    /// Size re-sort the results shown, stably (ties keep the search order).
    private var sortedResults: [FinderCore.Hit] {
        let results = searchViewModelResults
        guard currentSortColumn == .name || currentSortColumn == .size else { return results }
        let ascending = sortOrder == .forward
        return Array(results.enumerated()).sorted { lhs, rhs in
            let order: ComparisonResult
            if currentSortColumn == .name {
                order = lhs.element.name.localizedCaseInsensitiveCompare(rhs.element.name)
            } else {
                order = lhs.element.size == rhs.element.size ? .orderedSame
                    : (lhs.element.size < rhs.element.size ? .orderedAscending : .orderedDescending)
            }
            if order == .orderedSame { return lhs.offset < rhs.offset }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }.map(\.element)
    }

    private var actionButtons: some View {
        HStack {
            Button("Show in Finder", action: revealSelectedInFinder)
                .disabled(selectedHit == nil)
                .keyboardShortcut("r", modifiers: .command)
            Button("Quick Look", action: quickLookSelected)
                .disabled(selectedHit == nil)
            Button("Open", action: openSelectedFile)
                .disabled(selectedHit == nil)
                .keyboardShortcut(.return, modifiers: .command)
            Spacer()
        }
    }

    /// No Shift, Control, Option or Command; arrow keys carry other flags of their own.
    private func isPlain(_ press: KeyPress) -> Bool {
        press.modifiers.isDisjoint(with: [.shift, .control, .option, .command])
    }

    private func openSelectedFile() {
        guard let hit = selectedHit else { return }
        openFile(at: hit.path)
    }

    private var searchViewModelResults: [FinderCore.Hit] { searchViewModel.results }

    private var quickLookFocusedAction: QuickLookAction {
        QuickLookAction(isEnabled: selectedHit != nil) {
            quickLookSelected()
        }
    }

    private var fileOpenFocusedAction: FileOpenAction {
        FileOpenAction { openSelectedFile() }
    }

    private var selectedHit: FinderCore.Hit? {
        guard let selectedResultPath else { return nil }
        return searchViewModelResults.first { $0.path == selectedResultPath }
    }

    private var resultSummary: String {
        guard searchViewModel.hasSearch else { return "" }
        if searchViewModel.searchFailed { return "Search failed. Check what you typed, or rebuild the index." }
        let types = searchViewModel.extensions.count
        let count = "\(searchViewModelResults.count)" + (types == 0 ? "" : " in \(types) file type\(types == 1 ? "" : "s")")
        if sortBy == .lastOpened {
            return "Results: \(count) · Last opened is sorted among the \(SortOption.lastOpenedCandidates.formatted()) best matches"
        }
        // With nothing to rank by (file types alone, or words that only exclude), the index returns
        // date order, whose hits carry no score.
        let unranked = sortBy == .relevance && searchViewModelResults.first?.score == 0
        return "Results: \(count)" + (unranked ? " · newest first" : "")
    }

    private func showPicker() {
        pickFolder { url in
            do {
                try bookmarkStore.add(url: url)
                runFilteredSearch()
            } catch {
                NSLog("Failed to save bookmark: %{public}@", error.localizedDescription)
                addFolderError = error.localizedDescription
            }
        }
    }

    private func unavailableHelp(_ folder: BookmarkStore.UnavailableBookmark) -> String {
        switch folder.reason {
        case .notFound:
            return "QuietClerk can't find \(folder.displayPath). It may have been moved or deleted, or be on a disconnected drive."
        case .permissionUnusable:
            return "QuietClerk's saved permission for \(folder.displayPath) no longer works. This can happen after the login keychain is reset; the folder itself may be fine. Click Reconnect… and choose it again."
        }
    }

    /// Asks for the folder again and swaps in the new permission. A different folder replaces the
    /// saved one only after the user confirms it.
    private func reconnect(_ folder: BookmarkStore.UnavailableBookmark) {
        let original = folder.path.map { URL(fileURLWithPath: $0, isDirectory: true) }
        pickFolder(
            startingAt: original,
            message: "Choose “\(folder.name)” to let QuietClerk open it again.",
            prompt: "Reconnect"
        ) { url in
            if original.map(folderPathKey) != folderPathKey(url) {
                let alert = NSAlert()
                alert.messageText = "Use a different folder?"
                alert.informativeText = "You chose \(url.path). It will replace \(folder.displayPath) in Sources."
                alert.addButton(withTitle: "Replace")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            do {
                try bookmarkStore.reconnect(id: folder.id, to: url)
                runFilteredSearch()
            } catch {
                reconnectError = error.localizedDescription
            }
        }
    }

    private func toggleIndexing() {
        if indexCoordinator.isIndexing {
            indexCoordinator.userCancel()
        } else {
            indexCoordinator.startIndexing(roots: bookmarkStore.allBookmarkURLs, mode: .incremental)
        }
    }

    private func revealSelectedInFinder() {
        guard let hit = selectedHit else { return }
        presentFileActionAlert(revealInFinder(path: hit.path, bookmarkStore: bookmarkStore))
    }

    private func quickLookSelected() {
        guard let hit = selectedHit else { return }
        previewFile(at: hit.path)
    }

    /// `replacing`: show this file even when another preview is open, instead of closing that one.
    private func previewFile(at path: String, replacing: Bool = false) {
        if cloudResidency.isCloudOnlyNow(path: path, bookmarkStore: bookmarkStore) {
            offerDownload(of: path, then: .preview(over: replacing ? QuickLookCoordinator.shared.currentToken : nil))
            return
        }
        quickLook(path: path, bookmarkStore: bookmarkStore, host: hostWindow.window, replacing: replacing)
    }

    private func openFile(at path: String, with application: URL? = nil) {
        if cloudResidency.isCloudOnlyNow(path: path, bookmarkStore: bookmarkStore) {
            offerDownload(of: path, then: .open(application))
            return
        }
        openIndexedFile(path: path, with: application, bookmarkStore: bookmarkStore) { result in
            presentFileActionAlert(result)
        }
    }

    // MARK: - Right-click menu

    @ViewBuilder
    private func fileMenu(for path: String) -> some View {
        // Known now, so a file that takes this name while the menu is open isn't acted on instead.
        let cloudOnly = residency(ofIndexedFile: path, bookmarkStore: bookmarkStore) == .dataless
            ? identity(ofIndexedFile: path, bookmarkStore: bookmarkStore) : nil
        let openWith = appsToOpen(path: path)

        Button("Open", systemImage: "arrow.up.forward.app") {
            selectedResultPath = path
            openFile(at: path)
        }
        Menu("Open With") {
            ForEach(openWith.apps, id: \.url) { app in
                Button {
                    selectedResultPath = path
                    openFile(at: path, with: app.url)
                } label: {
                    Label {
                        Text(app.url == openWith.defaultApp ? "\(app.name) (default)" : app.name)
                    } icon: {
                        Image(nsImage: menuIcon(forApp: app.url))
                    }
                }
            }
        }
        .disabled(openWith.apps.isEmpty)
        Divider()
        Button("Quick Look", systemImage: "eye") {
            selectedResultPath = path
            previewFile(at: path, replacing: true)
        }
        Button("Show in Finder", systemImage: "folder") {
            selectedResultPath = path
            presentFileActionAlert(
                revealInFinder(path: path, bookmarkStore: bookmarkStore), title: "Can't Show File")
        }
        Divider()
        Button("Copy", systemImage: "doc.on.doc") {
            presentFileActionAlert(copyIndexedFile(path: path, bookmarkStore: bookmarkStore), title: "Can't Copy File")
        }
        Button("Copy as Pathname", systemImage: "text.quote") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        }
        Button("Share…", systemImage: "square.and.arrow.up") {
            selectedResultPath = path
            share(path)
        }
        if let cloudOnly {
            Divider()
            Button("Download", systemImage: "icloud.and.arrow.down") {
                selectedResultPath = path
                // Choosing it is the consent, so nothing more is asked.
                startDownload(of: path, agreed: cloudOnly, then: .nothing, window: nil)
            }
            .disabled(cloudDownloads.inProgress.contains(path))
        } else if let evictable = evictableFile(path: path, bookmarkStore: bookmarkStore) {
            Divider()
            Button("Free Up Space", systemImage: "icloud") {
                selectedResultPath = path
                freeUpSpace(path: path, agreed: evictable, bookmarkStore: bookmarkStore) { result in
                    _ = cloudResidency.isCloudOnlyNow(path: path, bookmarkStore: bookmarkStore)
                    presentFileActionAlert(result, title: "Can't Free Up Space")
                }
            }
        }
        Divider()
        Button("Move to Trash…", systemImage: "trash") {
            selectedResultPath = path
            confirmTrash(path)
        }
    }

    private func menuIcon(forApp url: URL) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    /// Where the share menu appears: the pointer's place in the window when Share was chosen.
    private struct ShareAnchor {
        weak var view: NSView?
        let point: NSPoint
    }

    private func share(_ path: String) {
        guard let window = hostWindow.window, let view = window.contentView else { return }
        let anchor = ShareAnchor(view: view, point: view.convert(window.mouseLocationOutsideOfEventStream, from: nil))
        if cloudResidency.isCloudOnlyNow(path: path, bookmarkStore: bookmarkStore) {
            offerDownload(of: path, then: .share(anchor))
        } else {
            showShareMenu(for: path, at: anchor)
        }
    }

    private func showShareMenu(for path: String, at anchor: ShareAnchor) {
        guard let view = anchor.view, view.window?.isVisible == true else { return }
        presentFileActionAlert(
            ShareSession.start(path: path, bookmarkStore: bookmarkStore, at: anchor.point, in: view),
            title: "Can't Share File")
    }

    private func confirmTrash(_ path: String) {
        guard let agreed = trashableEntry(atIndexedPath: path, bookmarkStore: bookmarkStore) else {
            presentFileActionAlert(
                .failed("It may have been moved already, or it is no longer a file."), title: "Can't Move to Trash")
            return
        }
        let url = URL(fileURLWithPath: path)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move “\(url.lastPathComponent)” to the Trash?"
        alert.informativeText = "It is in \(url.deletingLastPathComponent().path). If that folder syncs or is shared, "
            + "the file is removed there too, including for other people."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        moveToTrash(path: path, agreed: agreed, bookmarkStore: bookmarkStore) { result in
            guard result == .done else {
                presentFileActionAlert(result, title: "Can't Move to Trash")
                return
            }
            let isThisFile = { (other: String) in other.utf8.elementsEqual(path.utf8) }
            if QuickLookCoordinator.shared.previewedPaths.contains(where: isThisFile) {
                QuickLookCoordinator.shared.cleanup(.revoked)
            }
            guard searchViewModelResults.contains(where: { isThisFile($0.path) }) else { return }
            nextSelection = selectedResultPath.map(isThisFile) == true
                ? FileMenu.neighbor(of: path, in: sortedResults.map(\.path)) : selectedResultPath
            searchViewModel.removeResult(path: path)
        }
    }

    // MARK: - Cloud downloads

    private enum CloudFollowUp {
        /// In this app, or the default one.
        case open(URL?)
        /// `over`: the open preview (its token) that this one may replace.
        case preview(over: Int?)
        case share(ShareAnchor)
        case nothing

        var button: String {
            switch self {
            case .open: return "Download and Open"
            case .preview: return "Download and Preview"
            case .share: return "Download and Share"
            case .nothing: return "Download"
            }
        }

        var promise: String {
            switch self {
            case .open: return ", and it opens when it's ready."
            case .preview: return ", and the preview appears when it's ready."
            case .share: return ", and the share menu appears when it's ready."
            case .nothing: return "."
            }
        }
    }

    /// Offers to download a cloud-only file, then does what the user asked for. Nothing is
    /// downloaded without this answer.
    private func offerDownload(of path: String, then followUp: CloudFollowUp) {
        // Already on its way: the first request finishes the job.
        guard !cloudDownloads.inProgress.contains(path) else { return }
        guard let agreed = identity(ofIndexedFile: path, bookmarkStore: bookmarkStore) else {
            presentFileActionAlert(.unknown, title: "Can't Download File")
            return
        }
        let window = hostWindow.window
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Download “\(URL(fileURLWithPath: path).lastPathComponent)”?"
        alert.informativeText = "This file is only in the cloud. Your cloud service will download it to this Mac"
            + followUp.promise
        alert.addButton(withTitle: followUp.button)
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        startDownload(of: path, agreed: agreed, then: followUp, window: window)
    }

    private func startDownload(
        of path: String, agreed: FileIdentity, then followUp: CloudFollowUp, window: NSWindow?
    ) {
        cloudDownloads.download(path: path, agreed: agreed, bookmarkStore: bookmarkStore) { [weak window] result in
            // The badge agrees with the outcome at once.
            let stillCloudOnly = cloudResidency.isCloudOnlyNow(path: path, bookmarkStore: bookmarkStore)
            guard result == .done else {
                presentFileActionAlert(result, title: "Can't Download File")
                return
            }
            // Never asks again by itself.
            guard !stillCloudOnly else {
                presentFileActionAlert(
                    .failed("The file went back to the cloud right after downloading. Try again."),
                    title: "Can't Download File")
                return
            }
            switch followUp {
            case .nothing: break
            case .open(let application):
                openIndexedFile(path: path, with: application, bookmarkStore: bookmarkStore) {
                    presentFileActionAlert($0)
                }
            case .share(let anchor):
                // Not over whatever the user has moved on to.
                if window?.isKeyWindow == true { showShareMenu(for: path, at: anchor) }
            case .preview(let over):
                // Only if the user is still on this file, in this window or in the preview they asked
                // to replace; it is downloaded either way.
                let preview = QuickLookCoordinator.shared
                let replaces = preview.isVisible && over == preview.currentToken
                guard selectedResultPath == path, replaces || (!preview.isVisible && window?.isKeyWindow == true)
                else { return }
                quickLook(path: path, bookmarkStore: bookmarkStore, host: window, replacing: replaces)
            }
        }
    }

    private func binding(for bookmark: BookmarkStore.Bookmark) -> Binding<Bool> {
        Binding(
            get: { bookmarkStore.bookmarks.first { $0.id == bookmark.id }?.isEnabled ?? false },
            set: { newValue in
                bookmarkStore.setEnabled(newValue, id: bookmark.id)
                runFilteredSearch()
            }
        )
    }

    /// Every way of removing a folder goes through this one confirmation.
    private func removeButton(id: String, name: String, path: String) -> some View {
        Button {
            pendingRemoval = PendingRemoval(id: id, name: name, path: path)
        } label: {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .disabled(bookmarkStore.isReadOnly)
        .help("Remove this folder")
    }

    private func confirmRemoval(_ removal: PendingRemoval, eraseNow: Bool) {
        pendingRemoval = nil
        // Nothing else happens if the folder list could not be changed.
        guard bookmarkStore.remove(id: removal.id) else { return }
        runFilteredSearch()
        indexCoordinator.prunePriorityRoots(keeping: bookmarkStore.allBookmarkURLs)
        guard eraseNow else {
            // A run in progress or a pending night-time run still holds the removed folder.
            indexCoordinator.locationsRemoved(remaining: bookmarkStore.allBookmarkURLs)
            return
        }
        // Every remaining saved folder, on or off, is rebuilt; with none left the index is reset.
        let remaining = bookmarkStore.allBookmarkURLs
        if remaining.isEmpty {
            indexCoordinator.resetIndex()
        } else {
            indexCoordinator.rebuildIndex(roots: remaining)
        }
    }

   private func runFilteredSearch(limit: Int? = nil) {
        searchViewModel.activeRoots = bookmarkStore.enabledURLs
        if !searchViewModel.hasSearch {
            searchViewModel.clear()
            return
        }

        searchViewModel.runSearch(limit: limit)
    }

    private var statusSummary: String {
        let bookmarkCount = bookmarkStore.bookmarks.count
        if let indexed = indexCoordinator.lastIndexDate {
            let formatter = RelativeDateTimeFormatter()
            let relative = formatter.localizedString(for: indexed, relativeTo: Date())
            return "[\(bookmarkCount) folders] Last updated \(relative) — \(indexCoordinator.status)"
        }
        return "[\(bookmarkCount) folders] \(indexCoordinator.status)"
    }
}


/// Holds the window a view is in, without keeping it alive.
@MainActor
final class HostWindow {
    weak var window: NSWindow?
}

private struct HostWindowReader: NSViewRepresentable {
    let host: HostWindow

    func makeNSView(context: Context) -> NSView { ReportingView(host: host) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ReportingView: NSView {
        private let host: HostWindow

        init(host: HostWindow) {
            self.host = host
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { host.window = window }
        }
    }
}

fileprivate struct QuickLookAction {
    let isEnabled: Bool
    let perform: () -> Void
}

fileprivate struct QuickLookActionKey: FocusedValueKey {
    typealias Value = QuickLookAction
}

fileprivate extension FocusedValues {
    var quickLookAction: QuickLookAction? {
        get { self[QuickLookActionKey.self] }
        set { self[QuickLookActionKey.self] = newValue }
    }
}

struct QuickLookCommands: Commands {
    @FocusedValue(\.quickLookAction) private var quickLookAction

    var body: some Commands {
        CommandMenu("Preview") {
            Button("Quick Look") {
                quickLookAction?.perform()
            }
            .keyboardShortcut("y", modifiers: .command)
            .disabled(quickLookAction?.isEnabled != true)
        }
    }
}

struct FileOpenAction {
    let perform: () -> Void
}

struct FileOpenActionKey: FocusedValueKey {
    typealias Value = FileOpenAction
}

extension FocusedValues {
    var fileOpenAction: FileOpenAction? {
        get { self[FileOpenActionKey.self] }
        set { self[FileOpenActionKey.self] = newValue }
    }
}

struct FileCommands: Commands {
    @FocusedValue(\.fileOpenAction) private var fileOpenAction

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open") {
                fileOpenAction?.perform()
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(fileOpenAction == nil)
        }
    }
}

struct ShowHelpTopicKey: FocusedValueKey {
    typealias Value = Binding<HelpTopic?>
}

extension FocusedValues {
    var showHelpTopic: Binding<HelpTopic?>? {
        get { self[ShowHelpTopicKey.self] }
        set { self[ShowHelpTopicKey.self] = newValue }
    }
}

struct HelpCommands: Commands {
    @FocusedValue(\.showHelpTopic) private var showHelpTopic

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("How Indexing Works") {
                showHelpTopic?.wrappedValue = .howIndexingWorks
            }
            .disabled(showHelpTopic == nil)

            Button("Search Syntax & Tips") {
                showHelpTopic?.wrappedValue = .searchSyntax
            }
            .disabled(showHelpTopic == nil)

            Button("Quick Look Issues") {
                showHelpTopic?.wrappedValue = .quickLookIssues
            }
            .disabled(showHelpTopic == nil)

            Divider()

            Button("Adding Folders") {
                showHelpTopic?.wrappedValue = .addingLocations
            }
            .disabled(showHelpTopic == nil)

            Button("Managing Your Index") {
                showHelpTopic?.wrappedValue = .managingIndex
            }
            .disabled(showHelpTopic == nil)
        }
    }
}

struct ShowAboutKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

extension FocusedValues {
    var showAbout: Binding<Bool>? {
        get { self[ShowAboutKey.self] }
        set { self[ShowAboutKey.self] = newValue }
    }
}

struct AboutCommands: Commands {
    @FocusedValue(\.showAbout) private var showAbout

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About QuietClerk") {
                showAbout?.wrappedValue = true
            }
            .disabled(showAbout == nil)
        }
    }
}

struct InfoModalView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var indexCoordinator: IndexCoordinator

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "info.circle.fill")
                    .font(.title)
                    .foregroundColor(.accentColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text("About QuietClerk")
                        .font(.title2.bold())
                    Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button(action: { dismiss() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            // Content
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // Indexing Status
                    if indexCoordinator.isIndexing {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Image(systemName: indexCoordinator.currentPhase == .initial ? "hourglass" : "clock")
                                    .foregroundColor(.accentColor)
                                Text("Indexing in Progress")
                                    .font(.headline)
                            }

                            if indexCoordinator.currentPhase == .initial {
                                Text("**Phase 1: Quick Start** — Indexing your most recent files (last 90 days) for immediate search access. This typically takes just a few minutes.")
                                    .foregroundStyle(.secondary)
                            } else if indexCoordinator.currentPhase == .background {
                                Text("**Phase 2: Background Indexing** — Indexing older files in the background at low priority. Search is already available! This won't slow down your system.")
                                    .foregroundStyle(.secondary)
                            } else if indexCoordinator.currentPhase == .changes {
                                Text("**Updating changes** — Indexing files that changed in your folders a moment ago.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding()
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.accentColor.opacity(0.1))
                        )
                    }

                    // How Indexing Works
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Image(systemName: "gearshape.2")
                                .foregroundColor(.blue)
                            Text("How Indexing Works")
                                .font(.headline)
                        }

                        Text("QuietClerk uses a two-phase indexing approach:")
                            .font(.subheadline.bold())

                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                Text("1.")
                                    .fontWeight(.semibold)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("**Initial Phase** — Quickly indexes recent files (last 90 days) so you can start searching right away.")
                                    Text("Typical completion: 2-5 minutes")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            HStack(alignment: .top, spacing: 8) {
                                Text("2.")
                                    .fontWeight(.semibold)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("**Background Phase** — Automatically continues indexing older files at low priority without impacting system performance.")
                                    Text("Runs quietly in the background")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.leading)
                    }

                    Divider()

                    // Quick Look Limitations
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Image(systemName: "eye.trianglebadge.exclamationmark")
                                .foregroundColor(.orange)
                            Text("Quick Look Limitations")
                                .font(.headline)
                        }

                        Text("Quick Look preview may not work in these situations:")
                            .font(.subheadline)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "icloud")
                                    .foregroundColor(.orange)
                                    .frame(width: 20)
                                Text("**Cloud files** (iCloud, OneDrive) that haven't been downloaded to your Mac yet")
                            }

                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "hourglass")
                                    .foregroundColor(.orange)
                                    .frame(width: 20)
                                Text("**During heavy indexing** — Quick Look may be temporarily slow or unresponsive")
                            }
                        }
                        .padding(.leading)
                    }

                    Divider()

                    // Search Tips
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Image(systemName: "magnifyingglass.circle")
                                .foregroundColor(.green)
                            Text("Search Tips")
                                .font(.headline)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                Text("•")
                                Text("Use **ext:pdf** to search only PDF files")
                            }

                            HStack(alignment: .top, spacing: 8) {
                                Text("•")
                                Text("Use **quotes** for exact phrase matches: \"project report\"")
                            }

                            HStack(alignment: .top, spacing: 8) {
                                Text("•")
                                Text("Choose which folders to search with the checkboxes on the left")
                            }
                        }
                        .padding(.leading)
                    }

                    Divider()

                    // Open Source
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Image(systemName: "chevron.left.forwardslash.chevron.right")
                                .foregroundColor(.purple)
                            Text("Open Source")
                                .font(.headline)
                        }

                        Text("QuietClerk is **open source software** licensed under the MIT License.")
                            .font(.subheadline)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "lock.shield")
                                    .foregroundColor(.purple)
                                    .frame(width: 20)
                                Text("**Transparent & Secure** — You can audit the code to verify your privacy and security")
                            }

                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "building.2")
                                    .foregroundColor(.purple)
                                    .frame(width: 20)
                                Text("**Copyright © 2025 Codeaccelerate LLC**")
                            }

                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "arrow.up.forward.square")
                                    .foregroundColor(.purple)
                                    .frame(width: 20)
                                Button(action: {
                                    NSWorkspace.shared.open(URL(string: "https://github.com/DrDavidL/quietclerk")!)
                                }) {
                                    Text("View source code on GitHub")
                                }
                                .buttonStyle(.link)
                            }
                        }
                        .padding(.leading)

                        Text("Built with Swift, SwiftUI, and Tantivy (Apache 2.0). All dependencies are commercially compatible and privacy-respecting.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding()
            }

            Divider()

            // Footer
            HStack {
                Text("For more help topics, see the **Help** menu")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))
        }
        .frame(width: 600, height: 600)
    }
}

enum HelpTopic: String, Identifiable {
    case howIndexingWorks = "How Indexing Works"
    case searchSyntax = "Search Syntax & Tips"
    case quickLookIssues = "Quick Look Issues"
    case addingLocations = "Adding Folders"
    case managingIndex = "Managing Your Index"

    var id: String { rawValue }
}

struct HelpTopicView: View {
    @Environment(\.dismiss) private var dismiss
    let topic: HelpTopic

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "questionmark.circle.fill")
                    .font(.title)
                    .foregroundColor(.blue)

                Text(topic.rawValue)
                    .font(.title2.bold())

                Spacer()

                Button(action: { dismiss() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            // Content
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch topic {
                    case .howIndexingWorks:
                        howIndexingWorksContent
                    case .searchSyntax:
                        searchSyntaxContent
                    case .quickLookIssues:
                        quickLookIssuesContent
                    case .addingLocations:
                        addingLocationsContent
                    case .managingIndex:
                        managingIndexContent
                    }
                }
                .padding()
            }

            Divider()

            // Footer
            HStack {
                Spacer()
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))
        }
        .frame(width: 600, height: 500)
    }

    private var howIndexingWorksContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("QuietClerk uses a **two-phase indexing system** to get you searching quickly:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Phase 1: Quick Start**")
                    .font(.headline)

                Text("• Lists each folder; new files become searchable by name as they are listed")
                Text("• Then reads the text of the newest files from the last 90 days")
                Text("• Very large folders finish listing in Phase 2")
                Text("• A newly added folder goes first")
                Text("• Starts when you add a folder, open QuietClerk, or rebuild the index")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Phase 2: Background Indexing**")
                    .font(.headline)

                Text("• Automatically starts after Phase 1 completes")
                Text("• Reads the text of every other file, newest first")
                Text("• Runs at low priority to avoid slowing your system")
                Text("• Saves progress every few seconds, so you can search while it runs")
            }
            .padding(.leading)

            Text("**Why two phases?**")
                .font(.headline)

            Text("Most users need to find recent files quickly. The two-phase approach gives you immediate access to your recent work while building complete coverage in the background.")
        }
    }

    private var searchSyntaxContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("QuietClerk supports powerful search syntax to help you find exactly what you need.")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Basic Search**")
                    .font(.headline)

                Text("• **Simple terms**: Just type words to search file names and content")
                Text("• **Multiple words**: Searches for files containing all words")
                Text("• **Example**: `budget report` finds files with both \"budget\" and \"report\"")
                Text("• **Partial words**: the last word also matches longer words that start with it, from three letters, so `budg` finds \"budgeting\"")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**What Is Searched**")
                    .font(.headline)

                Text("• Every file's **name**, whatever its type")
                Text("• The **words inside** PDFs, Word (.docx), PowerPoint (.pptx, with speaker notes), Excel (.xlsx), text and code files")
                Text("• Not inside: scanned pages, numbers in Excel, the older .doc, .ppt and .xls formats, or cloud files you haven't downloaded")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Exact Phrases**")
                    .font(.headline)

                Text("• Use **quotes** for exact matches")
                Text("• **Example**: `\"quarterly report\"` finds only that exact phrase")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Wildcards**")
                    .font(.headline)

                Text("• `*` stands for any characters and `?` for exactly one; add at least two letters or digits")
                Text("• A `?` at the end of a word is ordinary punctuation")
                Text("• **Examples**:")
                Text("  • `*itis` — words that end in \"itis\"")
                Text("  • `organi?ation` — \"organisation\" and \"organization\"")
                Text("  • `report*.docx` — with a dot or other punctuation, it matches whole file names")
                Text("  • `\"heart fail\"*` — in a phrase, put the star after the closing quote")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**AND, OR, NOT**")
                    .font(.headline)

                Text("• Type them in **capital letters**; in lowercase they are ordinary words")
                Text("• **Examples**:")
                Text("  • `budget OR forecast` — files with either word")
                Text("  • `budget NOT draft`, or `budget -draft` — leaves out files with \"draft\"")
                Text("  • `(budget OR forecast) AND 2026` — brackets group words")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Filter by File Type**")
                    .font(.headline)

                Text("• Tick **File Types** on the left; with none ticked, every type is searched")
                Text("• Or type **ext:** in the search box")
                Text("• **Examples**:")
                Text("  • `ext:pdf budget` — PDF files containing \"budget\"")
                Text("  • `ext:docx` — All Word documents")
                Text("  • `ext:pptx sales` — PowerPoint files containing \"sales\"")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Quick Filters**")
                    .font(.headline)

                Text("• Click one, such as **PDF** or **Images**, to tick its file types; click it again to untick them")
                Text("• Your words stay in the search box, and you can tick or untick any type yourself")
                Text("• A search you saved with words brings back its own words and file types")
                Text("• Choose which **folders** to search with the checkboxes on the left")
            }
            .padding(.leading)
        }
    }

    private var quickLookIssuesContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Quick Look may not work properly in certain situations. Here's what to know:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Cloud Files Not Downloaded**")
                    .font(.headline)

                Text("• iCloud, OneDrive, and other cloud storage services may keep files in the cloud")
                Text("• Quick Look requires files to be downloaded to your Mac")
                Text("• **Solution**: Open or preview the file and choose **Download**; it opens when it's ready")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**During Heavy Indexing**")
                    .font(.headline)

                Text("• Quick Look may be slow or unresponsive during initial indexing (Phase 1)")
                Text("• Background indexing (Phase 2) shouldn't affect Quick Look performance")
                Text("• **Solution**: Wait a few minutes for initial indexing to complete")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**File Permissions**")
                    .font(.headline)

                Text("• Some files may require special permissions to preview")
                Text("• **Solution**: Use the keyboard shortcut **⌘↩** to open the file directly")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Tips**")
                    .font(.headline)

                Text("• Right-click a file for more: open it in another app, copy, share, or move it to the Trash")
                Text("• Click a file, or press **↓** in the search box, then press the **Space bar** to preview it or **↩** to open it")
                Text("• Use **⌘↩** to open files in their default application")
                Text("• Check the info button (ⓘ) during indexing for status updates")
            }
            .padding(.leading)
        }
    }

    private var addingLocationsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("You can add any folder on your Mac to search. Here's how:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Adding a Folder**")
                    .font(.headline)

                Text("1. Click the **Add Folder…** button")
                Text("2. Navigate to the folder you want to search")
                Text("3. Click **Add** to grant access")
                Text("4. Indexing starts right away, and QuietClerk keeps watching the folder for changes")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Recommended Folders**")
                    .font(.headline)

                Text("• **Documents** — Your main documents folder")
                Text("• **Desktop** — Files on your desktop")
                Text("• **Downloads** — Recently downloaded files")
                Text("• **Project folders** — Specific work directories")
                Text("• **Cloud storage** — iCloud, OneDrive, Dropbox folders")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Searching and Removing Folders**")
                    .font(.headline)

                Text("• Untick a folder to leave it out of searches; it stays indexed")
                Text("• If a folder shows as unavailable, click **Reconnect…** and choose it again")
                Text("• Click the trash button next to a folder to remove it")
                Text("• Files from a removed folder no longer appear in search results")
                Text("• You can add the folder again later if needed")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Privacy & Security**")
                    .font(.headline)

                Text("• QuietClerk uses secure bookmarks to access your folders")
                Text("• All indexing happens locally on your Mac")
                Text("• No data is sent to external servers")
                Text("• You can revoke access in System Settings → Privacy & Security")
            }
            .padding(.leading)
        }
    }

    private var managingIndexContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Keep your search index up to date and working efficiently:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Update Index**")
                    .font(.headline)

                Text("• Scans your folders for new and changed files")
                Text("• Uses **incremental indexing** — only processes changes")
                Text("• QuietClerk also watches your folders, so files you save are indexed within seconds")
                Text("• You can also manually trigger it with the **Update Index** button")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Rebuild Index**")
                    .font(.headline)

                Text("• Completely erases and recreates the search index")
                Text("• Use this if:")
                Text("  • Search results seem incomplete or incorrect")
                Text("  • You've moved or renamed many files")
                Text("  • You want to start fresh")
                Text("• **Warning**: This will re-index all files (may take a while)")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Canceling Indexing**")
                    .font(.headline)

                Text("• Click **Cancel** while indexing to stop the process")
                Text("• Partial progress is saved")
                Text("• You can resume later with **Update Index**")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Index Storage**")
                    .font(.headline)

                Text("• The search index is stored in your Library folder")
                Text("• It's automatically managed — no manual maintenance needed")
                Text("• Size varies based on number and type of files indexed")
            }
            .padding(.leading)

            VStack(alignment: .leading, spacing: 12) {
                Text("**Best Practices**")
                    .font(.headline)

                Text("• Let initial indexing complete for best search results")
                Text("• Use **Update Index** weekly if you add many new files")
                Text("• **Rebuild Index** only when necessary (it's time-consuming)")
            }
            .padding(.leading)
        }
    }
}

struct FirstRunGuideView: View {
    @EnvironmentObject private var bookmarkStore: BookmarkStore
    @Binding var isPresented: Bool
    /// Called with the error's description when the chosen folder couldn't be saved.
    var onAddFailed: (String) -> Void = { _ in }
    @State private var includeDocuments = true

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            // Header
            HStack(spacing: 12) {
                Image("MascotIdle")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 60, height: 60)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to QuietClerk!")
                        .font(.title.bold())
                    Text("Let's get started finding your files")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 8)

            Divider()

            // Default folder section
            VStack(alignment: .leading, spacing: 12) {
                Text("Choose folders to index")
                    .font(.headline)

                Text("We'll search for files in the folders you select. Most people keep their important files in Documents. Get Started opens a folder window there; click Add to give QuietClerk access.")
                    .font(.body)
                    .foregroundStyle(.secondary)

                Toggle(isOn: $includeDocuments) {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.blue)
                        Text(realUserDocumentsPath)
                            .font(.system(.body, design: .monospaced))
                    }
                }
                .toggleStyle(.checkbox)
            }
            .padding(.vertical, 8)

            Divider()

            // Cloud files info
            VStack(alignment: .leading, spacing: 12) {
                Label("About cloud files", systemImage: "info.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.blue)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Filename search works")
                                .font(.body)
                            Text("We can find cloud files by name and path")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Limited until downloaded")
                                .font(.body)
                            Text("Quick Look and content search require files to be downloaded locally from iCloud/OneDrive/Dropbox")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.vertical, 8)

            Divider()

            // Action buttons
            HStack {
                Button("Add More Folders Later") {
                    completeSetup(addDocuments: false)
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Get Started") {
                    completeSetup(addDocuments: includeDocuments)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 600)
    }

    /// The account's real Documents folder. In the sandbox, `NSHomeDirectory()` is the app's
    /// container, so the home directory comes from the user database.
    private var realUserDocumentsPath: String {
        let home = getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } }
            ?? "/Users/\(NSUserName())"
        return (home as NSString).appendingPathComponent("Documents")
    }

    /// The sandbox grants a folder only when the user picks it, so Documents is offered through
    /// the folder window, opened there, rather than saved by path.
    private func completeSetup(addDocuments: Bool) {
        if addDocuments {
            pickFolder(
                startingAt: URL(fileURLWithPath: realUserDocumentsPath, isDirectory: true),
                message: "Click Add to let QuietClerk index your Documents folder."
            ) { url in
                do {
                    try bookmarkStore.add(url: url)
                } catch {
                    NSLog("Failed to save the chosen folder: %{public}@", error.localizedDescription)
                    onAddFailed(error.localizedDescription)
                }
            }
        }

        // Mark first run as complete
        UserDefaults.standard.set(true, forKey: "firstRunCompleted")
        isPresented = false
    }
}

/// Confirms removing a saved folder, with the option to erase its text from the index right away.
private struct RemoveLocationSheet: View {
    let name: String
    let path: String
    let onCancel: () -> Void
    let onRemove: (_ eraseNow: Bool) -> Void
    @State private var eraseNow = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Remove “\(name)”?")
                .font(.headline)
            Text(path)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Text("Its files disappear from search now, except files that another saved location also includes. The folder itself isn't touched.")
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Also erase its files from the index now", isOn: $eraseNow)
            Text("Until then, their names and text stay in QuietClerk's index on this Mac. Erasing rebuilds the index for your other folders, which can take a while.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Remove", role: .destructive) { onRemove(eraseNow) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
