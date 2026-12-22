import SwiftUI
import AppKit

@main
enum Launcher {
    static func main() {
        // Launched by an MCP client: serve tools over stdio without starting the UI.
        if CommandLine.arguments.contains("--mcp") {
            MCPServer().run()
        } else {
            TimeTrackerApp.main()
        }
    }
}

struct TimeTrackerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = DataStore()
    @StateObject private var navigation = AppNavigation()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView()
                .environmentObject(store)
                .environmentObject(navigation)
        } label: {
            MenuBarLabel()
                .environmentObject(store)
        }
        .menuBarExtraStyle(.window)

        Window("Time Tracker", id: "main") {
            MainWindowView()
                .environmentObject(store)
                .environmentObject(navigation)
        }
        .defaultSize(width: 860, height: 560)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}
