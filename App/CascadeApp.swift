import AppKit
import SwiftUI
import UserNotifications

@main
struct CascadeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Cascade Downloader", id: "main") {
            MainView()
                .environment(appDelegate.manager)
                .frame(minWidth: 820, minHeight: 420)
        }
        .defaultSize(width: 1100, height: 620)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Download…") { appDelegate.manager.presentAddDialog() }
                    .keyboardShortcut("n")
                Button("Add from Clipboard") {
                    let text = NSPasteboard.general.string(forType: .string) ?? ""
                    appDelegate.manager.presentAddDialog(url: text.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            }
            CommandMenu("Downloads") {
                Button("Resume All") { appDelegate.manager.resumeAll() }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                Button("Pause All") { appDelegate.manager.pauseAll() }
                    .keyboardShortcut(".", modifiers: [.command, .option])
                Divider()
                Button("Clear Completed") { appDelegate.manager.clearCompleted() }
            }
        }

        Settings {
            SettingsView()
                .environment(appDelegate.manager)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let manager = DownloadManager()
    /// Set by MainView so we can reopen the window when a browser sends a download.
    var openMainWindow: (() -> Void)?
    private var scheduler: QueueScheduler?
    private var clipboard: ClipboardMonitor?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared
        Notifier.requestPermission()
        scheduler = QueueScheduler(manager: manager)
        clipboard = ClipboardMonitor(manager: manager)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { manager.handleOpenURL(url) }
        if !manager.pendingDrafts.isEmpty { showMainWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        manager.prepareForQuit()
        return .terminateNow
    }

    /// Keep running in the Dock after the window closes, like IDM, so browser
    /// downloads and schedules keep working.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func showMainWindow() {
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}
