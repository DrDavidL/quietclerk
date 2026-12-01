import AppKit
import Combine
import FinderCoreFFI
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

/// A floating, non-activating panel: typing goes to it while the app the user was in stays
/// active, so closing the panel returns focus there.
final class SearchPanel: NSPanel {
    var onCancel: (() -> Void)?
    var onKeyEquivalent: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onKeyEquivalent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// State and actions behind the panel's SwiftUI content.
@MainActor
final class SearchPanelModel: ObservableObject {
    enum Gate: Equatable {
        case checking
        case subscribe
        case noFolders
        case allFoldersOff
        case ready
    }

    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            // Results and selection belong to the old query; drop them before the new search
            // returns, so Return can never act on a stale hit.
            results = []
            selectedIndex = 0
            search()
        }
    }
    @Published private(set) var results: [FinderCore.Hit] = []
    @Published private(set) var searchFailed = false
    @Published var selectedIndex = 0
    @Published var message: String?
    @Published private(set) var gate: Gate = .checking

    let bookmarkStore: BookmarkStore
    let purchaseManager: PurchaseManager
    let indexCoordinator: IndexCoordinator
    private let searchModel: SearchViewModel
    private var cancellables: Set<AnyCancellable> = []

    /// Set once this presentation's entitlement refresh has confirmed access.
    private var presentationAuthorized = false
    /// True while an entitlement check for this presentation is running.
    private var isCheckingAccess = false
    private var presentationID = 0

    weak var searchField: NSTextField?
    var onOpenMainWindow: (() -> Void)?
    /// Called when access is lost or the folders change, so an open preview can be closed.
    var onAccessChanged: (() -> Void)?

    static let displayLimit = 20

    init(bookmarkStore: BookmarkStore, purchaseManager: PurchaseManager, indexCoordinator: IndexCoordinator) {
        self.bookmarkStore = bookmarkStore
        self.purchaseManager = purchaseManager
        self.indexCoordinator = indexCoordinator
        searchModel = SearchViewModel(indexCoordinator: indexCoordinator)

        searchModel.$results
            .sink { [weak self] hits in
                guard let self else { return }
                // Re-checked at publication: nothing is shown without confirmed access.
                self.results = self.canSearch ? hits : []
                if self.selectedIndex >= self.results.count { self.selectedIndex = 0 }
            }
            .store(in: &cancellables)
        searchModel.$searchFailed
            .sink { [weak self] failed in self?.searchFailed = failed }
            .store(in: &cancellables)

        purchaseManager.$subscriptionActive
            .combineLatest(purchaseManager.$isReady)
            .sink { [weak self] _, _ in
                // Published values arrive before the property changes; re-read on the next turn.
                DispatchQueue.main.async { self?.accessChanged() }
            }
            .store(in: &cancellables)
        bookmarkStore.$bookmarks
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.accessChanged() }
            }
            .store(in: &cancellables)
    }

    var canSearch: Bool {
        presentationAuthorized && purchaseManager.isReady && purchaseManager.hasAccessNow
            && !enabledRoots.isEmpty
    }

    var enabledRoots: [String] {
        bookmarkStore.bookmarks.filter(\.isEnabled).map { $0.url.standardizedFileURL.path }
    }

    var selectedHit: FinderCore.Hit? {
        results.indices.contains(selectedIndex) ? results[selectedIndex] : nil
    }

    /// Starts a presentation: access stays closed until a fresh entitlement check confirms it.
    func beginPresentation() {
        presentationID += 1
        presentationAuthorized = false
        message = nil
        checkAccess()
    }

    /// Confirms access with a fresh entitlement check for this presentation.
    private func checkAccess() {
        let id = presentationID
        isCheckingAccess = true
        updateGate()
        Task {
            // A superseded check (nil) is retried; only an authoritative answer opens access.
            var answer: Bool?
            for _ in 0..<5 where answer == nil {
                answer = await purchaseManager.refreshEntitlements()
                guard id == presentationID else { return }
            }
            presentationAuthorized = answer ?? false
            isCheckingAccess = false
            updateGate()
            search()
        }
    }

    func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
        selectedIndex = min(max(selectedIndex + delta, 0), results.count - 1)
    }

    func search() {
        guard canSearch else {
            searchModel.invalidate()
            results = []
            return
        }
        searchModel.activeRootPaths = enabledRoots
        searchModel.query = query
        searchModel.runSearch(limit: Self.displayLimit, debounce: .milliseconds(120))
    }

    func openMainWindow() {
        onOpenMainWindow?()
    }

    private func accessChanged() {
        // A subscription that became active while the panel was open (for example bought in the
        // main window) is confirmed with a fresh check rather than trusted as published.
        if !presentationAuthorized && !isCheckingAccess && purchaseManager.hasAccessNow {
            checkAccess()
        }
        updateGate()
        searchModel.invalidate()
        results = []
        onAccessChanged?()
        if canSearch { search() }
    }

    private func updateGate() {
        if !purchaseManager.isReady || isCheckingAccess {
            gate = .checking
        } else if !purchaseManager.hasAccessNow || !presentationAuthorized {
            gate = .subscribe
        } else if bookmarkStore.bookmarks.isEmpty {
            gate = .noFolders
        } else if enabledRoots.isEmpty {
            gate = .allFoldersOff
        } else {
            gate = .ready
        }
    }
}

/// Owns the panel window, shows and hides it, and runs its file actions.
@MainActor
final class SearchPanelController: NSObject, NSWindowDelegate {
    let panel: SearchPanel
    let model: SearchPanelModel

    private var isPresentingQuickLook = false
    /// The app that was frontmost when the panel opened.
    private var previousApp: NSRunningApplication?
    /// Set when QuietClerk activated itself so Quick Look could show.
    private var activatedForQuickLook = false
    /// Ignore the deactivation QuietClerk causes itself when handing focus back.
    private var suppressDeactivationHide = false
    private var observers: [NSObjectProtocol] = []
    /// Changes on every show and hide; async results from an earlier presentation are ignored.
    private var presentationID = 0

    init(model: SearchPanelModel) {
        self.model = model
        panel = SearchPanel(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 420),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered, defer: true)
        super.init()

        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: SearchPanelView(model: model, controller: self))
        panel.onCancel = { [weak self] in self?.hide(restoringFocus: true) }
        panel.onKeyEquivalent = { [weak self] event in self?.handleKeyEquivalent(event) ?? false }

        model.onAccessChanged = { [weak self] in self?.closePreviewIfUnauthorized() }

        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    // QuietClerk lost the foreground (it had been activated, for Quick Look or a
                    // window): the floating panel and its preview go too.
                    guard let self, self.panel.isVisible, !self.suppressDeactivationHide else { return }
                    self.hide(restoringFocus: false)
                }
            })
    }

    var isVisible: Bool { panel.isVisible }

    func toggle() {
        if panel.isVisible {
            hide(restoringFocus: true)
        } else {
            show()
        }
    }

    func show() {
        presentationID += 1
        previousApp = NSWorkspace.shared.frontmostApplication
        activatedForQuickLook = false
        model.beginPresentation()
        position()
        panel.orderFrontRegardless()
        panel.makeKey()
        focusField()
    }

    /// Hides the panel. `restoringFocus` hands focus back to the app the user was in if
    /// QuietClerk activated itself for Quick Look (Esc); Open and Reveal pass false because they
    /// move focus to another app anyway.
    func hide(restoringFocus: Bool) {
        presentationID += 1
        if QuickLookCoordinator.shared.isHosted(by: panel) {
            QuickLookCoordinator.shared.cleanup(.revoked)
        }
        isPresentingQuickLook = false
        panel.orderOut(nil)
        if restoringFocus { restorePreviousAppIfNeeded() }
        activatedForQuickLook = false
    }

    func focusField() {
        guard let field = model.searchField else { return }
        panel.makeFirstResponder(field)
        field.selectText(nil)
    }

    // MARK: - Actions

    func openSelected() {
        guard model.canSearch, let hit = model.selectedHit else { return }
        let presentation = presentationID
        openIndexedFile(path: hit.path, bookmarkStore: model.bookmarkStore) { [weak self] result in
            guard let self, self.presentationID == presentation else { return }
            if result == .done {
                self.hide(restoringFocus: false)
            } else {
                self.model.message = result.message
            }
        }
    }

    func revealSelected() {
        guard model.canSearch, let hit = model.selectedHit else { return }
        let result = revealInFinder(path: hit.path, bookmarkStore: model.bookmarkStore)
        if result == .done {
            hide(restoringFocus: false)
        } else {
            model.message = result.message
        }
    }

    func toggleQuickLook() {
        if QuickLookCoordinator.shared.isHosted(by: panel) {
            QuickLookCoordinator.shared.cleanup(.userDismissed)
            return
        }
        guard model.canSearch, let hit = model.selectedHit else { return }
        model.message = nil
        isPresentingQuickLook = true
        let token = QuickLookCoordinator.shared.present(
            paths: [hit.path], bookmarkStore: model.bookmarkStore, host: panel
        ) { [weak self] reason in
            self?.quickLookEnded(reason)
        }
        guard let token else { return }
        if QuickLookCoordinator.shared.isShowingCurrentPresentation { return }
        if NSApp.isActive {
            QuickLookCoordinator.shared.cleanup(.failed(.failed("Quick Look couldn't open this file.")))
        } else {
            activateForQuickLook(token: token)
        }
    }

    /// Quick Look did not appear while another app was active: activate QuietClerk, wait for the
    /// activation to land, then try once more, provided nothing changed in the meantime.
    private func activateForQuickLook(token: Int) {
        activatedForQuickLook = true
        var observer: NSObjectProtocol?
        var switchObserver: NSObjectProtocol?
        var finished = false
        // If the user moves to another app while activation is pending, give up quietly: no
        // preview over that app, and no handing focus back to the app they left.
        switchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard !finished, let app, app != NSRunningApplication.current else { return }
                finished = true
                if let token = observer { NotificationCenter.default.removeObserver(token); observer = nil }
                if let token = switchObserver { NSWorkspace.shared.notificationCenter.removeObserver(token); switchObserver = nil }
                // Only the preview this activation was for; a newer one is left alone.
                guard let self, QuickLookCoordinator.shared.currentToken == token else { return }
                self.activatedForQuickLook = false
                self.previousApp = nil
                QuickLookCoordinator.shared.cleanup(.revoked)
            }
        }
        let retry = { [weak self] in
            guard !finished else { return }
            finished = true
            if let token = observer {
                NotificationCenter.default.removeObserver(token)
                observer = nil
            }
            if let token = switchObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(token)
                switchObserver = nil
            }
            guard let self else { return }
            let coordinator = QuickLookCoordinator.shared
            guard coordinator.currentToken == token, self.panel.isVisible, self.model.canSearch else {
                return
            }
            // macOS may decline the activation, or the user may have moved to another app.
            guard NSApp.isActive, !self.userSwitchedApps() else {
                coordinator.cleanup(.failed(.failed("Quick Look couldn't open over the current app.")))
                return
            }
            self.panel.makeKey()
            QLPreviewPanel.shared().updateController()
            QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
            if !coordinator.isShowingCurrentPresentation {
                coordinator.cleanup(.failed(.failed("Quick Look couldn't open this file.")))
            }
        }
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { retry() } }
        NSApp.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { retry() }
    }

    private func quickLookEnded(_ reason: QuickLookEndReason) {
        isPresentingQuickLook = false
        switch reason {
        case .userDismissed:
            if panel.isVisible && model.canSearch {
                panel.makeKey()
                focusField()
            }
        case .failed(let result):
            // Keep the panel up with the message; Esc closes it and hands focus back.
            model.message = result.message
            if panel.isVisible { panel.makeKey() }
        case .closed:
            // Closed from its own button or by switching away. Keep the panel only if the user is
            // still with us. After QuietClerk activated itself, any other frontmost app (including
            // the one the user came from) means they left.
            let front = NSWorkspace.shared.frontmostApplication
            let otherWindowOfOurs = NSApp.keyWindow.map { $0 !== panel && !($0 is QLPreviewPanel) } ?? false
            let leftUs = otherWindowOfOurs || (activatedForQuickLook
                ? (front != nil && front != NSRunningApplication.current)
                : userSwitchedApps())
            if leftUs {
                activatedForQuickLook = false
                hide(restoringFocus: false)
            } else if panel.isVisible {
                panel.makeKey()
                focusField()
            }
        case .revoked:
            break
        }
    }

    private func closePreviewIfUnauthorized() {
        let coordinator = QuickLookCoordinator.shared
        // Only this panel's own preview; a main-window preview follows the main window's rules.
        guard coordinator.isHosted(by: panel) else { return }
        let roots = model.enabledRoots
        let stillAllowed = model.canSearch
            && coordinator.previewedPaths.allSatisfy { path in
                roots.contains { root in root == "/" || path == root || path.hasPrefix(root + "/") }
            }
        if !stillAllowed { coordinator.cleanup(.revoked) }
    }

    // MARK: - Focus

    private func userSwitchedApps() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front != NSRunningApplication.current && front != previousApp
    }

    private func restorePreviousAppIfNeeded() {
        guard activatedForQuickLook, let previousApp, !userSwitchedApps() else { return }
        activatedForQuickLook = false
        suppressDeactivationHide = true
        previousApp.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.suppressDeactivationHide = false
        }
    }

    // MARK: - Keys and window

    private func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.contains(.command) else { return false }
        if event.keyCode == 36 || event.keyCode == 76 {  // Return, keypad Enter
            revealSelected()
            return true
        }
        if event.charactersIgnoringModifiers?.lowercased() == "y" {
            toggleQuickLook()
            return true
        }
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !isPresentingQuickLook else { return }
        // Let a key change settle (for example Quick Look taking key) before deciding.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isPresentingQuickLook, !self.panel.isKeyWindow else { return }
            self.hide(restoringFocus: false)
        }
    }

    private func position() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let size = panel.frame.size
        let origin = NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.maxY - frame.height / 3 - size.height / 2)
        panel.setFrameOrigin(origin)
    }
}

// MARK: - SwiftUI content

struct SearchPanelView: View {
    @ObservedObject var model: SearchPanelModel
    let controller: SearchPanelController

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.title2)
                PanelSearchField(model: model, controller: controller)
                    .frame(height: 30)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let message = model.message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            Text("↩ Open   ⌘↩ Reveal in Finder   ⌘Y Quick Look   esc Close")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.vertical, 6)
        }
        .frame(width: 680, height: 420)
        .background(.regularMaterial)
    }

    @ViewBuilder
    private var content: some View {
        switch model.gate {
        case .checking:
            gateMessage("Checking your subscription…", button: nil)
        case .subscribe:
            gateMessage("Subscribe in QuietClerk to search.", button: "Open QuietClerk")
        case .noFolders:
            gateMessage("Add a folder in QuietClerk first.", button: "Open QuietClerk")
        case .allFoldersOff:
            gateMessage("All folders are turned off in QuietClerk.", button: "Open QuietClerk")
        case .ready:
            if model.searchFailed {
                gateMessage("Search failed. Try again, or rebuild the index in QuietClerk.", button: nil)
            } else if model.results.isEmpty {
                Text(model.query.trimmingCharacters(in: .whitespaces).isEmpty ? "Type to search your folders." : "No matches.")
                    .foregroundStyle(.secondary)
            } else {
                results
            }
        }
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(model.results.enumerated()), id: \.element.path) { index, hit in
                        PanelResultRow(hit: hit, isSelected: index == model.selectedIndex)
                            .id(index)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                model.selectedIndex = index
                                controller.openSelected()
                            }
                            .onTapGesture {
                                model.selectedIndex = index
                            }
                    }
                }
            }
            .onChange(of: model.selectedIndex) { _, index in
                proxy.scrollTo(index)
            }
        }
    }

    private func gateMessage(_ text: String, button: String?) -> some View {
        VStack(spacing: 12) {
            Text(text).foregroundStyle(.secondary)
            if let button {
                Button(button) {
                    controller.hide(restoringFocus: false)
                    model.openMainWindow()
                }
            }
        }
    }
}

struct PanelResultRow: View {
    let hit: FinderCore.Hit
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(hit.name)
                    .lineLimit(1)
                Text(folder)
                    .font(.caption)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.25) : .clear)
    }

    /// Icon from the file type only, so showing results needs no file access.
    private var icon: NSImage {
        let ext = (hit.name as NSString).pathExtension
        let type = UTType(filenameExtension: ext) ?? .data
        return NSWorkspace.shared.icon(for: type)
    }

    private var folder: String {
        let parent = (hit.path as NSString).deletingLastPathComponent
        return (parent as NSString).abbreviatingWithTildeInPath
    }
}

/// An AppKit text field, so Return, Esc and the arrow keys reach the panel reliably.
struct PanelSearchField: NSViewRepresentable {
    @ObservedObject var model: SearchPanelModel
    let controller: SearchPanelController

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = "Search files by name or content"
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 22)
        field.delegate = context.coordinator
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        model.searchField = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        if field.stringValue != model.query {
            field.stringValue = model.query
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, controller: controller)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        let model: SearchPanelModel
        let controller: SearchPanelController

        init(model: SearchPanelModel, controller: SearchPanelController) {
            self.model = model
            self.controller = controller
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            model.message = nil
            model.query = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                model.moveSelection(by: -1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                model.moveSelection(by: 1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                controller.openSelected()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                controller.hide(restoringFocus: true)
                return true
            default:
                return false
            }
        }
    }
}
