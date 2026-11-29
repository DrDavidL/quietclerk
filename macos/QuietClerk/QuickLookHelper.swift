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
            host.nextResponder = self
        }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cleanup(.closed) }
        }
        panel.updateController()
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

    /// Ends the current preview. Safe to call more than once.
    func cleanup(_ reason: QuickLookEndReason) {
        token += 1
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
        if let host, host.nextResponder === self {
            host.nextResponder = previousResponder
        }
        host = nil
        previousResponder = nil
        let ending = items
        items.removeAll()
        ending.forEach { $0.stopAccess() }
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().orderOut(nil)
        }
        let callback = onEnd
        onEnd = nil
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
        // Control can also end while the panel stays up for a new presentation; only a panel
        // that is actually gone ends the preview.
        if !panel.isVisible { cleanup(.closed) }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { items.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem {
        MainActor.assumeIsolated { items[index].url as NSURL }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        let commandY = event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "y"
        let spaceOrEscape = event.keyCode == 49 || event.keyCode == 53
        guard commandY || spaceOrEscape else { return false }
        MainActor.assumeIsolated { cleanup(.userDismissed) }
        return true
    }
}

/// Main-window Quick Look: previews in the key window and shows an alert when it can't.
@MainActor
func quickLook(path: String, bookmarkStore: BookmarkStore) {
    guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
    if QuickLookCoordinator.shared.isVisible {
        QuickLookCoordinator.shared.toggleOff()
        return
    }
    QuickLookCoordinator.shared.present(paths: [path], bookmarkStore: bookmarkStore, host: window) { reason in
        if case .failed(let result) = reason {
            presentFileActionAlert(result)
        }
    }
}
