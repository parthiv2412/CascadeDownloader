import Foundation

/// A download request sent to the Cascade app by the browser extension
/// (through the native messaging host or the Safari extension handler),
/// or by any other tool that opens a `cascade://add?d=...` URL.
struct CascadeRequest: Codable, Equatable {
    /// "file" for a normal download, "media" for something the video grabber found.
    var kind: String = "file"
    var url: String
    var filename: String?
    var referrer: String?
    var userAgent: String?
    /// Cookie header value ("a=1; b=2") for the URL, supplied by the extension.
    var cookies: String?
    var pageTitle: String?
    var pageURL: String?
    /// For media: "file", "hls" or "dash".
    var mediaType: String?
    var isLive: Bool?
    var audioOnly: Bool?
    /// Extra links for a batch add (e.g. "Download all links").
    var urls: [String]?
    /// The video's poster image on the page, embedded as cover art.
    var posterURL: String?
    /// Labelled facts found on the page ("Release date" → "2024-05-01"), saved as metadata.
    var details: [String: String]?
    /// Shared secret proving the request came from Cascade's own native host.
    /// Requests without a valid token always show the confirmation dialog.
    var token: String?
}

enum CascadeLink {
    static let scheme = "cascade"
    static let nativeHostName = "io.github.parthiv2412.cascade"

    /// Folder shared by the app and the native messaging host.
    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Cascade Downloader", isDirectory: true)
    }

    static var tokenFile: URL { supportDirectory.appendingPathComponent("host-token") }

    static func makeURL(for request: CascadeRequest) -> URL? {
        guard let data = try? JSONEncoder().encode(request) else { return nil }
        let encoded = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var components = URLComponents()
        components.scheme = scheme
        components.host = "add"
        components.queryItems = [URLQueryItem(name: "d", value: encoded)]
        return components.url
    }

    static func decode(_ url: URL) -> CascadeRequest? {
        guard url.scheme == scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }

        // Plain form: cascade://add?url=https://...
        if let plain = components.queryItems?.first(where: { $0.name == "url" })?.value {
            return CascadeRequest(url: plain)
        }
        guard var encoded = components.queryItems?.first(where: { $0.name == "d" })?.value else { return nil }
        encoded = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 { encoded += "=" }
        guard let data = Data(base64Encoded: encoded) else { return nil }
        return try? JSONDecoder().decode(CascadeRequest.self, from: data)
    }
}
