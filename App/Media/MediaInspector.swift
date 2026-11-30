import Foundation

/// Looks at a stream manifest before downloading it: is it HLS or DASH, is it live,
/// and is it DRM-protected? Protected streams are refused.
struct MediaInfo {
    var kind: DownloadKind
    var isLive: Bool
    /// True for HLS (.m3u8), false for DASH or plain files.
    var isHLS = false
}

enum MediaInspector {
    /// Key systems that mean real DRM (FairPlay, Widevine, PlayReady) rather than
    /// plain AES-128 segment encryption, which is part of the HLS standard.
    private static let drmMarkers = [
        "sample-aes", "com.apple.streamingkeydelivery", "com.apple.fps",
        "edef8ba9-79d6-4ace-a3c8-27dcd51d21ed", "com.widevine",
        "9a04f079-9840-4286-ab92-e65be0885f95", "com.microsoft.playready",
    ]

    static func looksLikeHLS(_ url: String, mime: String? = nil) -> Bool {
        let lower = url.lowercased()
        return lower.contains(".m3u8") || (mime?.lowercased().contains("mpegurl") ?? false)
    }

    static func looksLikeDASH(_ url: String, mime: String? = nil) -> Bool {
        let lower = url.lowercased()
        return lower.contains(".mpd") || (mime?.lowercased().contains("dash+xml") ?? false)
    }

    static func inspect(_ record: DownloadRecord, session: URLSession = .shared) async throws -> MediaInfo {
        guard let url = URL(string: record.url) else { throw DownloadError.badURL }
        let (text, response) = try await fetchText(url, record: record, session: session)
        let mime = (response as? HTTPURLResponse)?.mimeType

        if text.hasPrefix("#EXTM3U") || looksLikeHLS(record.url, mime: mime) {
            return try await inspectHLS(text: text, base: response.url ?? url, record: record, session: session)
        }
        if text.contains("<MPD") || looksLikeDASH(record.url, mime: mime) {
            if containsDRM(text) || text.contains("<ContentProtection") { throw DownloadError.drmProtected }
            let live = text.range(of: #"type\s*=\s*"dynamic""#, options: .regularExpression) != nil
            return MediaInfo(kind: live ? .live : .dash, isLive: live)
        }
        return MediaInfo(kind: .file, isLive: false)
    }

    private static func inspectHLS(text: String, base: URL, record: DownloadRecord, session: URLSession) async throws -> MediaInfo {
        if containsDRM(text) { throw DownloadError.drmProtected }

        var mediaPlaylist = text
        if text.contains("#EXT-X-STREAM-INF") {
            // Master playlist: check the highest-bandwidth variant.
            if let variant = bestVariant(in: text, base: base) {
                let (variantText, _) = try await fetchText(variant, record: record, session: session)
                if containsDRM(variantText) { throw DownloadError.drmProtected }
                mediaPlaylist = variantText
            }
        }
        let ended = mediaPlaylist.contains("#EXT-X-ENDLIST")
        let vod = mediaPlaylist.contains("#EXT-X-PLAYLIST-TYPE:VOD")
        let live = !(ended || vod)
        return MediaInfo(kind: live ? .live : .hls, isLive: live, isHLS: true)
    }

    private static func containsDRM(_ text: String) -> Bool {
        let keyLines = text.components(separatedBy: .newlines).filter {
            $0.hasPrefix("#EXT-X-KEY") || $0.hasPrefix("#EXT-X-SESSION-KEY") || $0.contains("ContentProtection")
        }
        return keyLines.contains { line in
            let lower = line.lowercased()
            return drmMarkers.contains { lower.contains($0) }
        }
    }

    static func bestVariant(in text: String, base: URL) -> URL? {
        let lines = text.components(separatedBy: .newlines)
        var best: (bandwidth: Int, url: URL)?
        for (i, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF") {
            var bandwidth = 0
            if let range = line.range(of: #"BANDWIDTH=(\d+)"#, options: .regularExpression) {
                bandwidth = Int(line[range].dropFirst("BANDWIDTH=".count)) ?? 0
            }
            guard let uriLine = lines[(i + 1)...].first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                  let url = URL(string: uriLine.trimmingCharacters(in: .whitespaces), relativeTo: base)?.absoluteURL
            else { continue }
            if best == nil || bandwidth > best!.bandwidth { best = (bandwidth, url) }
        }
        return best?.url
    }

    private static func fetchText(_ url: URL, record: DownloadRecord, session: URLSession) async throws -> (String, URLResponse) {
        let request = RequestBuilder.request(for: url, record: record)
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DownloadError.httpStatus(http.statusCode)
        }
        // Manifests are small; if this is a big binary file, don't decode it all.
        let prefix = data.prefix(2 * 1024 * 1024)
        let text = String(decoding: prefix, as: UTF8.self)
        return (text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}").union(.whitespaces)), response)
    }
}
