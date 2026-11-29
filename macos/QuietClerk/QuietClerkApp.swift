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
    }
}

/// Gives AppKit code a way to open a new main window through SwiftUI.
private struct MainWindowOpener: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .onAppear {
                AppDelegate.openMainWindowAction = { openWindow(id: "main") }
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
