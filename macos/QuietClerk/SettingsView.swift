import SwiftUI

struct SettingsView: View {
    @AppStorage(SortOption.storageKey) private var defaultSort: SortOption = .relevance
    @EnvironmentObject private var coverageSettings: ContentCoverageSettings
    @EnvironmentObject private var indexCoordinator: IndexCoordinator
    @EnvironmentObject private var quickFilters: QuickFilterStore
    @EnvironmentObject private var hotKeyController: HotKeyController
    @EnvironmentObject private var bookmarkStore: BookmarkStore
    @State private var showQuarantined = false

    var body: some View {
        TabView {
            indexingSettingsTab
                .tabItem {
                    Label("Indexing", systemImage: "gearshape")
                }

            searchPanelTab
                .tabItem {
                    Label("Search Panel", systemImage: "magnifyingglass")
                }

            fileTypeFiltersTab
                .tabItem {
                    Label("Quick Filters", systemImage: "line.3.horizontal.decrease.circle")
                }
        }
        .frame(width: 600, height: 500)
    }

    private var indexingSettingsTab: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Indexing")
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                Text("Content coverage: \(labelText)")
                    .font(.subheadline)

                Slider(
                    value: coverageSettings.bindingForSlider(),
                    in: coverageSettings.sliderRange,
                    step: 1
                )
                .disabled(coverageSettings.isOverrideActive)

                Text(
                    "Indexes the first \(headText) and the final \(tailText) of each file (\(labelText) total)."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)

                if coverageSettings.isOverrideActive {
                    Text("Currently overridden by the QUIETCLERK_CONTENT_PERCENT environment variable.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Schedule automatic updates between 2–4 AM", isOn: $indexCoordinator.scheduleWindowEnabled)
                    .toggleStyle(.switch)

                if let nextRun = indexCoordinator.nextScheduledRun {
                    Text("Next scheduled run: \(scheduleFormatter.string(from: nextRun))")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }

            quarantineSection

            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { coverageSettings.refreshPolicy() }
    }

    @ViewBuilder
    private var quarantineSection: some View {
        let paths = indexCoordinator.quarantinedPaths
        if !paths.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(paths.count) document\(paths.count == 1 ? "" : "s") couldn't be read and are searchable by name only.")
                    .font(.subheadline)
                Text("Their text stopped QuietClerk's document reader (a damaged or unusual file). They are tried again when the file changes.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack {
                    Button(showQuarantined ? "Hide" : "Show") { showQuarantined.toggle() }
                    Button("Retry") {
                        indexCoordinator.retryQuarantined(roots: bookmarkStore.allBookmarkURLs)
                    }
                }
                if showQuarantined {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(paths, id: \.self) { path in
                                Text((path as NSString).abbreviatingWithTildeInPath)
                                    .font(.caption)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxHeight: 120)
                }
            }
        }
    }

    private var searchPanelTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Search Panel")
                .font(.headline)

            Picker("Shortcut", selection: $hotKeyController.findHotKey) {
                ForEach(FindHotKey.allCases) { key in
                    Text(key.title).tag(key)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 260)

            if hotKeyController.registrationFailed {
                Text("QuietClerk couldn't register that shortcut. Choose another.")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            Text("Press the shortcut anywhere to open the search panel. Another app or a system shortcut can take the same keys without macOS telling QuietClerk; if the panel doesn't appear, choose a different shortcut.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Picker("Default sort", selection: $defaultSort) {
                ForEach(SortOption.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 260)

            Text("Each time the panel opens, and in new QuietClerk windows. ⌘1–5 in the panel changes it until the panel closes. Last Opened sorts the \(SortOption.lastOpenedCandidates.formatted()) best matches.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var fileTypeFiltersTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Quick Filters")
                .font(.headline)
            Text("Quick filters are in the main window. Click **Custom…** to save a search under a name, right-click a filter to edit or delete it, and drag filters to reorder them.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Restoring the defaults brings back the built-in file-type filters as they shipped, including any you deleted. Your saved searches are kept.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Restore Default Filters") {
                quickFilters.restoreBuiltIns()
            }
            .disabled(quickFilters.isUnreadable)
            if quickFilters.isUnreadable {
                Text("Your saved filters couldn't be read. Starting over replaces them with the filters from before this version, or the defaults.")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Start Over") { quickFilters.startOver() }
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var labelText: String {
        String(format: "%.0f%%", coverageSettings.effectivePercentage)
    }

    private var headText: String {
        String(format: "%.1f%%", coverageSettings.headPercentage)
    }

    private var tailText: String {
        String(format: "%.1f%%", coverageSettings.tailPercentage)
    }

    private var scheduleFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }
}

#Preview {
    SettingsView()
        .environmentObject(ContentCoverageSettings())
        .environmentObject(IndexCoordinator())
        .environmentObject(QuickFilterStore())
        .environmentObject(HotKeyController())
        .environmentObject(BookmarkStore())
}
