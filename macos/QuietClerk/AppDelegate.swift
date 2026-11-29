import SwiftUI
import AppKit

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    // One instance of each shared model for the whole app. SwiftUI scenes and the search panel
    // read these; nothing else creates them.
    let bookmarkStore = BookmarkStore()
    let coverageSettings = ContentCoverageSettings()
    let purchaseManager = PurchaseManager()
    let indexCoordinator = IndexCoordinator()
    let fileTypeFilters = FileTypeFilters()
    let hotKeyController = HotKeyController()

    private var searchPanelController: SearchPanelController?

    /// Opens a new main window; set by the SwiftUI scene once it is available.
    static var openMainWindowAction: (() -> Void)?
    /// Windows of the main scene, registered by the scene itself.
    static let mainWindows = NSHashTable<NSWindow>.weakObjects()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await purchaseManager.start() }

        // Index even when no window is restored, so a new or wiped index is rebuilt.
        indexCoordinator.applySamplingPolicy(coverageSettings.samplingPolicy)
        indexCoordinator.requestIncrementalIndexIfNeeded(roots: bookmarkStore.allBookmarkURLs)

        let model = SearchPanelModel(
            bookmarkStore: bookmarkStore, purchaseManager: purchaseManager, indexCoordinator: indexCoordinator)
        model.onOpenMainWindow = { AppDelegate.showMainWindow() }
        let controller = SearchPanelController(model: model)
        searchPanelController = controller

        hotKeyController.onFind = { [weak controller] in controller?.toggle() }
        hotKeyController.registerFindHotKey()
    }

    /// Opens the search panel (from the menu-bar item); leaves it alone when already open.
    func showSearchPanel() {
        guard let controller = searchPanelController, !controller.isVisible else { return }
        controller.show()
    }

    func applicationWillTerminate(_ notification: Notification) {
        HotKeyCenter.shared.unregisterAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Don't quit when the last window is closed: background indexing and the search panel
        // keep working.
        false
    }

    /// Brings the main window forward, opening one if none exists. Never picks the search panel,
    /// Quick Look or Settings.
    static func showMainWindow() {
        NSApp.activate()
        if let main = mainWindows.allObjects.first {
            main.makeKeyAndOrderFront(nil)
        } else if let open = openMainWindowAction {
            open()
        } else {
            // No main window has appeared yet this session: use File > New Window.
            let newWindow = NSApp.mainMenu?.items
                .compactMap(\.submenu)
                .flatMap(\.items)
                .first { $0.keyEquivalent == "n" && $0.keyEquivalentModifierMask == .command }
            if let newWindow, let action = newWindow.action {
                NSApp.sendAction(action, to: newWindow.target, from: newWindow)
            }
        }
    }
}
