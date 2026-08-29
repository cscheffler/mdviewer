import AppCore
import SwiftUI

/// Entry point. Scenes and wiring only — everything else lives in AppCore.
@main
struct MDViewerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var workspace = Workspace()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(workspace)
                .task { LaunchInbox.shared.attach(workspace) }
        }
        .defaultSize(width: 1100, height: 720)
        .commands { AppCommands(workspace: workspace) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    /// Every entry point — Finder, Dock drop, `open -a` — arrives here (§9.5).
    func application(_ application: NSApplication, open urls: [URL]) {
        LaunchInbox.shared.receive(urls)
    }

    /// One window holds all session state, so closing it must not quit (§9.6).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
