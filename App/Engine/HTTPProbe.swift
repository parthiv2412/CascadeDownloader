import Foundation
import UniformTypeIdentifiers

/// What we learn about a URL before downloading it.
struct ProbeResult {
    var finalURL: URL
    var totalBytes: Int64?
    var acceptsRanges: Bool
    var etag: String?
    var lastModified: String?
    var suggestedFileName: String
    var mimeType: String?
}

enum DownloadError: LocalizedError {
    case badURL
    case httpStatus(Int)
    case notRangeable
    case fileChangedOnServer
    case drmProtected
    case ffmpegMissing
    case ffmpegFailed(String)
    case cancelled
    case other(String)

    var errorDescription: String? {
        switch self {
        case .badURL: "The link isn't a valid http or https URL."
        case .httpStatus(let code): "The server answered HTTP \(code) (\(HTTPURLResponse.localizedString(forStatusCode: code)))."
        case .notRangeable: "The server doesn't support resuming this file."
        case .fileChangedOnServer: "The file changed on the server since the download started, so it was restarted."
        case .drmProtected: "This stream is DRM-protected. Cascade doesn't download protected content."
        case .ffmpegMissing: "FFmpeg wasn't found. Build it with scripts/build-ffmpeg.sh or install it with Homebrew (brew install ffmpeg)."
        case .ffmpegFailed(let message): "FFmpeg failed: \(message)"
        case .cancelled: "Cancelled."
        case .other(let message): message
        }
    }
}

enum RequestBuilder {
    /// "https://example.com:8443/page" → "https://example.com:8443"
    static func origin(of urlString: String) -> String? {
        guard let url = URL(string: urlString), let scheme = url.scheme, let host = url.host else { return nil }
        if let port = url.port { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    static func request(for url: URL, record: DownloadRecord) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        if let ua = record.userAgent, !ua.isEmpty {
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if let referrer = record.referrer, !referrer.isEmpty {
            request.setValue(referrer, forHTTPHeaderField: "Referer")
            // Stream CDNs often check Origin as well (players fetch manifests with CORS).
            if record.kind != .file, let origin = origin(of: referrer) {
                request.setValue(origin, forHTTPHeaderField: "Origin")
            }
        }
        if let cookies = record.cookies, !cookies.isEmpty {
            request.setValue(cookies, forHTTPHeaderField: "Cookie")
        }
        // Ask for the raw bytes so Content-Length matches what's on disk.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }
}

enum HTTPProbe {
    /// Repeats a first request that failed for a passing reason (busy server, dropped connection).
    static func retrying<T>(_ attempts: Int = 3, _ work: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await work()
            } catch {
                attempt += 1
                let passing: Bool
                if case DownloadError.httpStatus(let code) = error {
                    passing = [408, 429, 500, 502, 503, 504].contains(code)
                } else {
                    passing = [.timedOut, .networkConnectionLost].contains((error as? URLError)?.code)
                }
                if !passing || attempt > attempts || Task.isCancelled { throw error }
                try await Task.sleep(nanoseconds: UInt64(pow(2, Double(attempt - 1)) * 1_000_000_000))
            }
        }
    }

    /// Sends `GET` with `Range: bytes=0-0`. Servers that support ranges answer 206 with
    /// the full size in Content-Range; others answer 200 with the whole body (which we
    /// stop reading immediately). This is more reliable than HEAD.
    static func probe(_ url: URL, record: DownloadRecord, session: URLSession,
                      useRange: Bool = true) async throws -> ProbeResult {
        var request = RequestBuilder.request(for: url, record: record)
        if useRange { request.setValue("bytes=0-0", forHTTPHeaderField: "Range") }

        let (bytes, response) = try await session.bytes(for: request)
        bytes.task.cancel()

        guard let http = response as? HTTPURLResponse else { throw DownloadError.other("Not an HTTP response.") }
        if http.statusCode == 416 && useRange {
            // Empty files have no byte 0; ask for the whole file instead.
            return try await probe(url, record: record, session: session, useRange: false)
        }
        guard (200..<300).contains(http.statusCode) else { throw DownloadError.httpStatus(http.statusCode) }

        let finalURL = http.url ?? url
        var total: Int64?
        var ranges = false

        if http.statusCode == 206,
           let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = contentRange.lastIndex(of: "/") {
            let sizePart = contentRange[contentRange.index(after: slash)...]
            if let size = Int64(sizePart.trimmingCharacters(in: .whitespaces)) {
                total = size
                ranges = true
            }
        } else if http.expectedContentLength > 0 {
            total = http.expectedContentLength
        }

        let name = fileName(from: http, url: finalURL)
        return ProbeResult(
            finalURL: finalURL,
            totalBytes: total,
            acceptsRanges: ranges,
            etag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
            suggestedFileName: name,
            mimeType: http.mimeType
        )
    }

    static func fileName(from response: HTTPURLResponse, url: URL) -> String {
        if let disposition = response.value(forHTTPHeaderField: "Content-Disposition"),
           let name = parseContentDisposition(disposition) {
            return sanitize(name)
        }
        var name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        if name.isEmpty || name == "/" { name = url.host ?? "download" }
        if (name as NSString).pathExtension.isEmpty,
           let mime = response.mimeType,
           let ext = UTType(mimeType: mime)?.preferredFilenameExtension {
            name += ".\(ext)"
        }
        return sanitize(name)
    }

    /// Handles `filename*=UTF-8''name%20here.zip` and `filename="name.zip"`.
    static func parseContentDisposition(_ value: String) -> String? {
        // Split at semicolons, except inside a quoted name.
        var parts = [""]
        var quoted = false
        for ch in value {
            if ch == "\"" { quoted.toggle() }
            if ch == ";" && !quoted { parts.append("") } else { parts[parts.count - 1].append(ch) }
        }
        parts = parts.map { $0.trimmingCharacters(in: .whitespaces) }
        for part in parts where part.lowercased().hasPrefix("filename*=") {
            var v = String(part.dropFirst("filename*=".count))
            if let range = v.range(of: "''") { v = String(v[range.upperBound...]) }
            if let decoded = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).removingPercentEncoding,
               !decoded.isEmpty { return decoded }
        }
        for part in parts where part.lowercased().hasPrefix("filename=") {
            let v = String(part.dropFirst("filename=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if !v.isEmpty { return v }
        }
        return nil
    }

    static func sanitize(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\\0")
        let cleaned = name.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = cleaned.hasPrefix(".") ? "_" + cleaned.dropFirst() : cleaned
        return trimmed.isEmpty ? "download" : String(trimmed.prefix(240))
    }
}
