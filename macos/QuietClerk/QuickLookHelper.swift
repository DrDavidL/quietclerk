import AppKit
import DocumentText
import QuickLookUI

/// Why a Quick Look preview ended.
enum QuickLookEndReason {
    /// The user closed it with ⌘Y, Space or Esc.
    case userDismissed
    /// Closed by the panel's close button, another window taking over, or an app switch.
    case closed
    /// It could not be shown.
    case failed(FileActionResult)
    /// Closed by QuietClerk (subscription lost, folder removed, search panel hidden).
    case revoked
}

/// Hosts the shared Quick Look panel for one window at a time.
///
/// Every way a preview can end runs `cleanup(_:)` once: it restores the host window's responder
/// chain, releases folder access, closes the panel, and reports the reason.
@MainActor
final class QuickLookCoordinator: NSResponder, QLPreviewPanelDelegate, QLPreviewPanelDataSource {
    static let shared = QuickLookCoordinator()

    private struct ScopedItem {
        let path: String
        let url: URL
        let stopAccess: () -> Void
    }

    private var items: [ScopedItem] = []
    private weak var host: NSWindow?
    private var previousResponder: NSResponder?
    private var onEnd: ((QuickLookEndReason) -> Void)?
    private var closeObserver: NSObjectProtocol?
    private var token = 0

    /// Paths currently shown in the preview.
    var previewedPaths: [String] { items.map(\.path) }

    var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    /// True when the preview panel is up and showing this coordinator's current items, not just
    /// a visible window.
    var isShowingCurrentPresentation: Bool {
        guard isVisible, !items.isEmpty, let panel = QLPreviewPanel.shared() else { return false }
        return panel.currentController as AnyObject? === self && panel.dataSource === self
    }

    /// True when the current preview belongs to `window`.
    func isHosted(by window: NSWindow) -> Bool {
        host === window && !items.isEmpty
    }

    /// Presentation token; bumped by every present and cleanup, so delayed work can tell whether
    /// the preview it was started for is still the current one.
    var currentToken: Int { token }

    /// Shows `paths` in Quick Look attached to `host`. Returns the presentation token, or nil if
    /// nothing could be shown (`onEnd` has then already been called with `.failed`).
    @discardableResult
    func present(
        paths: [String], bookmarkStore: BookmarkStore, host: NSWindow,
        onEnd: ((QuickLookEndReason) -> Void)? = nil
    ) -> Int? {
        cleanup(.revoked)
        token += 1

        var firstFailure: FileActionResult = .noAccess
        items = paths.compactMap { path in
            guard let scoped = bookmarkStore.scopedURL(forAbsolutePath: path) else { return nil }
            switch FileReader.residency(of: scoped.url) {
            case .resident:
                return ScopedItem(path: path, url: scoped.url, stopAccess: scoped.stopAccess)
            case .dataless:
                firstFailure = .dataless
            case .unknown:
                firstFailure = .unknown
            }
            scoped.stopAccess()
            return nil
        }
        self.onEnd = onEnd
        guard !items.isEmpty, let panel = QLPreviewPanel.shared() else {
            cleanup(.failed(firstFailure))
            return nil
        }

        self.host = host
        if host.nextResponder !== self {
            previousResponder = host.nextResponder
            // Keep the rest of the chain reachable while the coordinator sits in it.
            nextResponder = previousResponder
            host.nextResponder = self
        }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cleanup(.closed) }
        }
        panel.updateController()
        // If this coordinator already controls the panel (a second preview in the same window),
        // AppKit does not call beginPreviewPanelControl again: reattach and reload here.
        if panel.currentController as AnyObject? === self {
            panel.delegate = self
            panel.dataSource = self
        }
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
        return token
    }

    /// Closes the preview if it is showing; returns true if it was.
    @discardableResult
    func toggleOff() -> Bool {
        guard isVisible || !items.isEmpty else { return false }
        cleanup(.userDismissed)
        return true
    }

    /// Ends the current preview. Safe to call more than once, including re-entrantly from AppKit:
    /// the presentation's state is taken and cleared before any AppKit call.
    func cleanup(_ reason: QuickLookEndReason) {
        token += 1
        let callback = onEnd
        onEnd = nil
        // Detach before the items go away, so the panel cannot ask for an item that no longer exists.
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() {
            if panel.dataSource === self { panel.dataSource = nil }
            if panel.delegate === self { panel.delegate = nil }
        }
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
        if let host, host.nextResponder === self {
            host.nextResponder = previousResponder
        }
        host = nil
        previousResponder = nil
        nextResponder = nil
        let ending = items
        items.removeAll()
        ending.forEach { $0.stopAccess() }
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().orderOut(nil)
        }
        callback?(reason)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.delegate = self
        panel.dataSource = self
        panel.reloadData()
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.delegate = nil
        panel.dataSource = nil
        // Losing control ends this presentation, unless control comes straight back (AppKit can
        // end and re-begin control while a new presentation is set up). Decide on the next turn.
        let ending = token
        DispatchQueue.main.async { [weak self] in
            guard let self, self.token == ending, !self.items.isEmpty else { return }
            let panel = QLPreviewPanel.shared()
            if panel?.currentController as AnyObject? !== self || panel?.isVisible != true {
                self.cleanup(.closed)
            }
        }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { items.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem {
        MainActor.assumeIsolated {
            // A request based on an earlier item count gets an empty item instead of a crash.
            items.indices.contains(index) ? items[index].url as NSURL : NSURL(string: "about:blank")!
        }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        let commandY = event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "y"
        let spaceOrEscape = event.keyCode == 49 || event.keyCode == 53
        guard commandY || spaceOrEscape else { return false }
        // Still holding the key that opened the preview.
        guard !event.isARepeat else { return true }
        MainActor.assumeIsolated { cleanup(.userDismissed) }
        return true
    }
}

/// Main-window Quick Look, attached to `host`; shows an alert when it can't. An open preview is
/// closed, or with `replacing` changed to this file.
@MainActor
func quickLook(path: String, bookmarkStore: BookmarkStore, host: NSWindow?, replacing: Bool = false) {
    guard let window = host ?? NSApp.mainWindow else { return }
    if QuickLookCoordinator.shared.isVisible, !replacing {
        QuickLookCoordinator.shared.toggleOff()
        return
    }
    QuickLookCoordinator.shared.present(paths: [path], bookmarkStore: bookmarkStore, host: window) { reason in
        if case .failed(let result) = reason {
            presentFileActionAlert(result)
        }
    }
}
