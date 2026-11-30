import AppKit
import SafariServices

/// Receives runtime.sendNativeMessage() calls from the Safari build of the extension
/// and hands downloads to the Cascade app through its cascade:// URL scheme.
///
/// The Safari extension runs sandboxed and can't read the native host token, so
/// requests from Safari always show Cascade's confirmation dialog.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {

    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey]

        let reply = handle(message as? [String: Any] ?? [:])
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: reply]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

    private func handle(_ message: [String: Any]) -> [String: Any] {
        switch message["type"] as? String ?? "" {
        case "ping":
            return ["ok": true, "version": "0.1.0", "safari": true]

        case "add":
            guard let raw = message["request"],
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  var request = try? JSONDecoder().decode(CascadeRequest.self, from: data),
                  let scheme = URL(string: request.url)?.scheme?.lowercased(),
                  ["http", "https"].contains(scheme) else {
                return ["ok": false, "error": "Invalid request"]
            }
            request.token = nil
            guard let url = CascadeLink.makeURL(for: request) else {
                return ["ok": false, "error": "Could not encode request"]
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open(url, configuration: config, completionHandler: nil)
            return ["ok": true]

        default:
            return ["ok": false, "error": "Unknown message type"]
        }
    }
}
