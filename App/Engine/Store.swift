import Foundation
import Security

/// Everything Cascade remembers between launches, saved as JSON in
/// ~/Library/Application Support/Cascade Downloader/state.json.
struct PersistedState: Codable {
    var downloads: [DownloadRecord] = []
    var categories: [DownloadCategory] = []
    var queues: [DownloadQueue] = []
    var settings = AppSettings()
}

final class Store {
    private let url: URL
    private let ioQueue = DispatchQueue(label: "cascade.store")

    init() {
        let dir = CascadeLink.supportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("state.json")
    }

    func load() -> PersistedState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(PersistedState.self, from: data)
    }

    /// Writes the state on a background queue (or synchronously, e.g. at quit).
    /// Callers throttle how often this runs.
    func save(_ state: PersistedState, immediately: Bool = false) {
        let url = self.url
        let work = {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(state) else { return }
            try? data.write(to: url, options: .atomic)
            // The file can hold cookies, so keep it private to this user.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        if immediately {
            ioQueue.sync(execute: work)
        } else {
            ioQueue.async(execute: work)
        }
    }

    /// Random secret shared with the native messaging host (see NativeHost/main.swift).
    static func ensureHostToken() -> String {
        let file = CascadeLink.tokenFile
        if let data = try? Data(contentsOf: file),
           let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           token.count >= 32 {
            return token
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        try? FileManager.default.createDirectory(at: CascadeLink.supportDirectory, withIntermediateDirectories: true)
        try? token.write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return token
    }
}
