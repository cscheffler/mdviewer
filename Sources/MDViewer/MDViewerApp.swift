import AppCore
import SwiftUI

/// Entry point. Scenes and wiring only — everything else lives in AppCore.
@main
struct MDViewerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    static let mainWindowID = "main"

    var body: some Scene {
        // One `Window`, not a `WindowGroup`: one window holds all session
        // state (§9.3), and a group opens another window over the same
        // workspace for every incoming document — verified, five `open -a`
        // calls left six windows stacked on one another.
        Window("MDViewer", id: Self.mainWindowID) {
            RootScene(workspace: appDelegate.workspace, settings: appDelegate.settings)
        }
        .defaultSize(width: MainWindow.defaultSize.width, height: MainWindow.defaultSize.height)
        .commands {
            AppCommands(workspace: appDelegate.workspace, settings: appDelegate.settings)
        }

        // §8.2. The same two objects the main window holds, so a change made
        // here reaches the document already on screen with no plumbing between
        // the scenes.
        Settings {
            SettingsView()
                .environment(appDelegate.workspace)
                .environment(appDelegate.settings)
        }
    }
}

/// Wiring: gives AppCore the one thing it cannot do for itself — reopening a
/// closed `Window` scene — and hands over the queued launch URLs once the
/// workspace is on screen (§9.5).
private struct RootScene: View {
    let workspace: Workspace
    let settings: SettingsStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        RootView()
            .environment(workspace)
            .environment(settings)
            .task {
                MainWindow.raise = {
                    openWindow(id: MDViewerApp.mainWindowID)
                    NSApp.activate()
                    NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let workspace = Workspace()
    let persistence = Persistence.applicationSupport()
    lazy var settings = SettingsStore(store: persistence.store)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        persistence.attach(workspace: workspace, settings: settings)
        // §9.5: incoming URLs are queued until this has run. Restoring after a
        // Finder open would otherwise bury the opened document behind the
        // restored tabs, or overwrite it.
        if settings.flag("app.restoreTabs") {
            persistence.restore(into: workspace)
        }
        LaunchInbox.shared.attach(workspace)
    }

    /// §9.3: a force-quit must lose nothing. Everything still sitting behind a
    /// debounce is written here.
    func applicationWillTerminate(_ notification: Notification) {
        persistence.flushOnQuit()
    }

    /// Every entry point — Finder, Dock drop, `open -a` — arrives here (§9.5).
    func application(_ application: NSApplication, open urls: [URL]) {
        LaunchInbox.shared.receive(urls)
    }

    /// One window holds all session state, so closing it must not quit (§9.6).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// ⌘Q with unsaved buffers. M0 has no draft journal — that is M6 — so the
    /// documents are reviewed one by one and a cancel stops the quit (§9.3).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        persistence.flushOnQuit()
        guard workspace.tabs.contains(where: { workspace.needsSavePrompt($0) }) else {
            return .terminateNow
        }
        Task {
            let clear = await DocumentActions.reviewBeforeQuitting(workspace)
            NSApp.reply(toApplicationShouldTerminate: clear)
        }
        return .terminateLater
    }
}
