import Foundation

// cascade-nmh: the native messaging host that Chrome, Brave, Edge, Arc, Vivaldi and
// Firefox launch when the Cascade extension calls runtime.sendNativeMessage().
//
// Protocol: each message is a 32-bit length (native byte order, little-endian on Macs)
// followed by that many bytes of UTF-8 JSON. We answer every message with one reply.
//
// Messages:
//   {"type":"ping"}                         -> {"ok":true,"version":"0.1.0"}
//   {"type":"add","request":{...}}          -> {"ok":true}
//
// "add" requests are forwarded to the app by opening a cascade:// URL in the
// background, tagged with the shared token so the app knows they came from here.

let hostVersion = "0.1.0"

func readMessage() -> [String: Any]? {
    let stdin = FileHandle.standardInput
    let lengthData = stdin.readData(ofLength: 4)
    guard lengthData.count == 4 else { return nil }
    let length = lengthData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    guard length > 0, length < 8 * 1024 * 1024 else { return nil }
    let body = stdin.readData(ofLength: Int(length))
    guard body.count == Int(length) else { return nil }
    return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
}

func writeMessage(_ object: [String: Any]) {
    guard let body = try? JSONSerialization.data(withJSONObject: object) else { return }
    var length = UInt32(body.count)
    let header = Data(bytes: &length, count: 4)
    FileHandle.standardOutput.write(header)
    FileHandle.standardOutput.write(body)
}

func readToken() -> String? {
    guard let data = try? Data(contentsOf: CascadeLink.tokenFile) else { return nil }
    return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The app bundle this host lives in (…/Cascade Downloader.app/Contents/MacOS/cascade-nmh).
func containingAppURL() -> URL? {
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return app.pathExtension == "app" ? app : nil
}

func openInApp(_ url: URL) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    var args = ["-g"] // don't steal focus; the app decides whether to show a dialog
    if let app = containingAppURL() {
        args += ["-a", app.path]
    }
    args.append(url.absoluteString)
    process.arguments = args
    // stdout is the messaging channel; never let a child process write to it.
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    } catch {
        return false
    }
}

func handle(_ message: [String: Any]) -> [String: Any] {
    let type = message["type"] as? String ?? ""
    switch type {
    case "ping":
        return ["ok": true, "version": hostVersion]

    case "add":
        guard let raw = message["request"],
              let data = try? JSONSerialization.data(withJSONObject: raw),
              var request = try? JSONDecoder().decode(CascadeRequest.self, from: data) else {
            return ["ok": false, "error": "Invalid request"]
        }
        guard let scheme = URL(string: request.url)?.scheme?.lowercased(),
              ["http", "https"].contains(scheme) else {
            return ["ok": false, "error": "Only http and https links are supported"]
        }
        request.token = readToken()
        guard let url = CascadeLink.makeURL(for: request) else {
            return ["ok": false, "error": "Could not encode request"]
        }
        return openInApp(url) ? ["ok": true] : ["ok": false, "error": "Could not open Cascade Downloader"]

    default:
        return ["ok": false, "error": "Unknown message type"]
    }
}

while let message = readMessage() {
    writeMessage(handle(message))
}
exit(0)
