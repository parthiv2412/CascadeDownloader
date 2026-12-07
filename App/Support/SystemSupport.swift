import AppKit
import Foundation
import UserNotifications

enum Notifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func notify(title: String, body: String, fileURL: URL? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let fileURL { content.userInfo = ["path": fileURL.path] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

/// Clicking a "Download complete" notification reveals the file in Finder.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["path"] as? String {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

enum SystemActions {
    static func perform(_ action: AfterQueueAction) {
        switch action {
        case .nothing:
            break
        case .quitApp:
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NSApp.terminate(nil) }
        case .sleep:
            guard Edition.hasPowerActions else { return }
            // pmset needs no special permission to sleep the Mac.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = ["sleepnow"]
            try? process.run()
        case .shutDown:
            guard Edition.hasPowerActions else { return }
            // Asks System Events (macOS will request Automation permission the first time).
            let script = NSAppleScript(source: "tell application \"System Events\" to shut down")
            var error: NSDictionary?
            script?.executeAndReturnError(&error)
        }
    }
}

/// Writes native messaging host manifests so Chromium browsers and Firefox can launch
/// `cascade-nmh`. Runs at every launch, so moving the app keeps working.
enum NativeHostInstaller {
    /// Fixed by the "key" in Extension/manifest.base.json, so it's the same on every Mac.
    static let chromeExtensionID = "bjolkeadalgkbmbcoihcllpgcndfklel"
    static let firefoxExtensionID = "cascade@parthiv2412.github.io"

    struct Browser: Identifiable {
        var id: String { name }
        let name: String
        /// Folder that must exist for the browser to be considered installed.
        let profileDir: String
        let isFirefox: Bool
        var hostDir: String { (profileDir as NSString).appendingPathComponent("NativeMessagingHosts") }
    }

    static var browsers: [Browser] {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path
        func p(_ s: String) -> String { (support as NSString).appendingPathComponent(s) }
        return [
            Browser(name: "Google Chrome", profileDir: p("Google/Chrome"), isFirefox: false),
            Browser(name: "Chromium", profileDir: p("Chromium"), isFirefox: false),
            Browser(name: "Brave", profileDir: p("BraveSoftware/Brave-Browser"), isFirefox: false),
            Browser(name: "Microsoft Edge", profileDir: p("Microsoft Edge"), isFirefox: false),
            Browser(name: "Arc", profileDir: p("Arc/User Data"), isFirefox: false),
            Browser(name: "Vivaldi", profileDir: p("Vivaldi"), isFirefox: false),
            Browser(name: "Opera", profileDir: p("com.operasoftware.Opera"), isFirefox: false),
            Browser(name: "Firefox", profileDir: p("Mozilla"), isFirefox: true),
        ]
    }

    static var hostExecutable: URL? {
        guard let dir = Bundle.main.executableURL?.deletingLastPathComponent() else { return nil }
        let url = dir.appendingPathComponent("cascade-nmh")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static func isInstalled(_ browser: Browser) -> Bool {
        let file = (browser.hostDir as NSString).appendingPathComponent("\(CascadeLink.nativeHostName).json")
        return FileManager.default.fileExists(atPath: file)
    }

    static func browserPresent(_ browser: Browser) -> Bool {
        FileManager.default.fileExists(atPath: browser.profileDir)
    }

    @discardableResult
    static func installAll() -> [String] {
        guard Edition.hasNativeMessaging else { return [] }
        guard let host = hostExecutable else { return [] }
        var installed: [String] = []
        for browser in browsers where browserPresent(browser) {
            var manifest: [String: Any] = [
                "name": CascadeLink.nativeHostName,
                "description": "Cascade Downloader",
                "path": host.path,
                "type": "stdio",
            ]
            if browser.isFirefox {
                manifest["allowed_extensions"] = [firefoxExtensionID]
            } else {
                manifest["allowed_origins"] = ["chrome-extension://\(chromeExtensionID)/"]
            }
            do {
                try FileManager.default.createDirectory(atPath: browser.hostDir, withIntermediateDirectories: true)
                let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .withoutEscapingSlashes])
                let file = (browser.hostDir as NSString).appendingPathComponent("\(CascadeLink.nativeHostName).json")
                try data.write(to: URL(fileURLWithPath: file), options: .atomic)
                installed.append(browser.name)
            } catch {
                NSLog("Cascade: couldn't install native host for \(browser.name): \(error)")
            }
        }
        return installed
    }
}
