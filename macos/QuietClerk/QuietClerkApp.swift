import SwiftUI
import FinderCoreFFI

@main
struct QuietClerkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView(indexCoordinator: appDelegate.indexCoordinator)
                .environmentObject(appDelegate.bookmarkStore)
                .environmentObject(appDelegate.coverageSettings)
                .environmentObject(appDelegate.purchaseManager)
                .environmentObject(appDelegate.indexCoordinator)
                .environmentObject(appDelegate.fileTypeFilters)
                .background(MainWindowOpener())
        }
        .defaultSize(width: 1100, height: 700)
        .windowResizability(.contentSize)
        .commands {
            AboutCommands()
            QuickLookCommands()
            FileCommands()
            HelpCommands()

            // File menu - New Window command
            CommandGroup(replacing: .newItem) {
                NewWindowButton()
            }

            // Window menu - reopen main window
            CommandGroup(after: .windowList) {
                Divider()
                Button("Main Window") {
                    AppDelegate.showMainWindow()
                }
                .keyboardShortcut("1", modifiers: .command)
            }
        }
        Settings {
            SettingsView()
                .environmentObject(appDelegate.coverageSettings)
                .environmentObject(appDelegate.indexCoordinator)
                .environmentObject(appDelegate.fileTypeFilters)
                .environmentObject(appDelegate.hotKeyController)
                .environmentObject(appDelegate.bookmarkStore)
        }
        // A template symbol, so it follows light, dark and tinted menu bars. The Dock icon stays.
        MenuBarExtra("QuietClerk", systemImage: "doc.text.magnifyingglass") {
            MenuBarMenu(hotKeyController: appDelegate.hotKeyController) {
                appDelegate.showSearchPanel()
            }
        }
    }
}

/// The menu-bar item's menu: Find, the main window, Settings and Quit.
private struct MenuBarMenu: View {
    @ObservedObject var hotKeyController: HotKeyController
    let onFind: () -> Void
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Find…") {
            // After the menu has closed, so the panel takes key focus and remembers the app the
            // user was in.
            DispatchQueue.main.async { onFind() }
        }
        .keyboardShortcut(findShortcut)
        Button("Open QuietClerk Window") {
            if AppDelegate.mainWindows.allObjects.isEmpty {
                // No main window yet (or all closed): open one through this scene directly.
                NSApp.activate()
                openWindow(id: "main")
            } else {
                AppDelegate.showMainWindow()
            }
        }
        Button("Settings…") {
            NSApp.activate()
            openSettings()
        }
        .keyboardShortcut(",", modifiers: .command)
        Divider()
        Button("Quit QuietClerk") { NSApp.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }

    /// Shows the registered global shortcut next to Find; none when it is off or was refused.
    private var findShortcut: KeyboardShortcut? {
        guard !hotKeyController.registrationFailed else { return nil }
        switch hotKeyController.findHotKey {
        case .shiftCommandSpace: return KeyboardShortcut(.space, modifiers: [.shift, .command])
        case .controlShiftSpace: return KeyboardShortcut(.space, modifiers: [.control, .shift])
        case .optionSpace: return KeyboardShortcut(.space, modifiers: .option)
        case .off: return nil
        }
    }
}

/// Gives AppKit code a way to open a new main window through SwiftUI, and registers this
/// scene's window as a main window.
private struct MainWindowOpener: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        WindowRegistrar()
            .onAppear {
                AppDelegate.openMainWindowAction = { openWindow(id: "main") }
            }
    }
}

private struct WindowRegistrar: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { RegisteringView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class RegisteringView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { AppDelegate.mainWindows.add(window) }
        }
    }
}

// Helper view to create a new window using SwiftUI's openWindow action
struct NewWindowButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("New Window") {
            openWindow(id: "main")
        }
        .keyboardShortcut("n", modifiers: .command)
    }
}
