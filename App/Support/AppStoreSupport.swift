import AppKit
import Foundation

/// Which build this is. The Mac App Store build is compiled with the `APPSTORE` flag
/// (the "AppStore" configuration in project.yml): it runs in the App Sandbox and leaves out
/// the parts Apple doesn't accept there (see docs/APP_STORE.md).
enum Edition {
    #if APPSTORE
    static let isAppStore = true
    #else
    static let isAppStore = false
    #endif

    /// The video grabber (HLS/DASH/live recording, "Download video" button) is left out of the
    /// App Store build: App Review guideline 5.2.3 rejects apps that save media from third-party sites.
    static var hasVideoGrabber: Bool { !isAppStore }
    /// Chrome/Firefox native messaging needs files written into the browsers' own folders,
    /// which a sandboxed app can't do. The App Store build talks to Safari only.
    static var hasNativeMessaging: Bool { !isAppStore }
    /// Sleep and shut down after a queue need pmset / System Events, which the sandbox blocks.
    static var hasPowerActions: Bool { !isAppStore }
}

/// Keeps access to folders the user picked, across launches.
///
/// In the App Sandbox the app can only write where the user chose a folder in an open panel
/// (plus ~/Downloads, through the downloads entitlement). A security-scoped bookmark remembers
/// that choice. Outside the sandbox these calls are harmless no-ops.
enum FolderAccess {
    private static let defaultsKey = "FolderAccess.bookmarks"
    private static var active: [String: URL] = [:]

    /// Call with every folder the user picks in an NSOpenPanel.
    static func remember(_ url: URL) {
        #if APPSTORE
        guard let data = try? url.bookmarkData(options: .withSecurityScope,
                                              includingResourceValuesForKeys: nil, relativeTo: nil) else { return }
        var all = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        all[url.path] = data
        UserDefaults.standard.set(all, forKey: defaultsKey)
        start(url)
        #endif
    }

    /// Call once at launch: reopens every remembered folder for the life of the app.
    static func restoreAll() {
        #if APPSTORE
        let all = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        var refreshed = all
        for (path, data) in all {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                     relativeTo: nil, bookmarkDataIsStale: &stale) else {
                refreshed[path] = nil
                continue
            }
            if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope,
                                                       includingResourceValuesForKeys: nil, relativeTo: nil) {
                refreshed[path] = fresh
            }
            start(url)
        }
        UserDefaults.standard.set(refreshed, forKey: defaultsKey)
        #endif
    }

    private static func start(_ url: URL) {
        guard active[url.path] == nil else { return }
        if url.startAccessingSecurityScopedResource() {
            active[url.path] = url
        }
    }
}

/// App Review guideline 5.1.2(i): ask before sending anything to a third-party AI service.
/// Subtitle translation sends the subtitle text (never audio or video) to the service the user picked.
enum AIConsent {
    private static func key(_ provider: TranslationProvider) -> String { "AIConsent.\(provider.rawValue)" }

    static func isGranted(_ provider: TranslationProvider) -> Bool {
        UserDefaults.standard.bool(forKey: key(provider))
    }

    static func revoke(_ provider: TranslationProvider) {
        UserDefaults.standard.removeObject(forKey: key(provider))
    }

    /// Returns true if the user has agreed, asking once if they haven't been asked yet.
    @MainActor
    static func ensure(_ provider: TranslationProvider) -> Bool {
        if provider.isLocal || isGranted(provider) { return true }
        let alert = NSAlert()
        alert.messageText = "Send subtitle text to \(provider.displayName)?"
        alert.informativeText = """
        To translate subtitles into English, Cascade sends the transcribed subtitle text of \
        the video to \(provider.displayName), using your own API key. Audio, video and file \
        names stay on your Mac. \(provider.displayName) handles the text under its own terms \
        and privacy policy.

        You can change this by removing the API key in Settings → Subtitles.
        """
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don’t Allow")
        NSApp.activate(ignoringOtherApps: true)
        let allowed = alert.runModal() == .alertFirstButtonReturn
        if allowed { UserDefaults.standard.set(true, forKey: key(provider)) }
        return allowed
    }
}

enum SafariExtensionInfo {
    /// Bundle identifier of the CascadeSafariExtension target (project.yml).
    static let identifier = "io.github.parthiv2412.CascadeDownloader.SafariExtension"
}
