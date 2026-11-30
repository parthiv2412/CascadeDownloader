import Foundation

/// Writes the page title, the video's poster (as cover art) and labelled page details
/// into a finished MP4 / M4A / MP3, by remuxing with FFmpeg (no re-encoding).
///
/// Where the details go, so they show up in Finder, QuickTime, Music/TV, VLC and Infuse:
///
/// | Page label                         | Tag                                  |
/// |------------------------------------|--------------------------------------|
/// | page title                         | title                                |
/// | Release date / Release / Date      | date                                 |
/// | Actress / Actor / Cast / Starring  | artist (all names, comma-separated)  |
/// | Genre / Category                   | genre                                |
/// | Maker / Studio / Label / Publisher | album                                |
/// | Code / ID                          | episode_id                           |
/// | every label                        | comment + description, one per line  |
final class MediaTagger {
    private let ffmpeg: URL
    private let session: URLSession
    private let logURL: URL?

    init(ffmpeg: URL, session: URLSession, logURL: URL?) {
        self.ffmpeg = ffmpeg
        self.session = session
        self.logURL = logURL
    }

    static func canTag(_ url: URL) -> Bool {
        ["mp4", "m4v", "mov", "m4a", "mp3"].contains(url.pathExtension.lowercased())
    }

    static func hasMetadata(_ record: DownloadRecord) -> Bool {
        let title = record.videoTitle?.trimmingCharacters(in: .whitespaces) ?? ""
        return !title.isEmpty || !(record.details ?? [:]).isEmpty || record.posterURL != nil
    }

    // MARK: Mapping

    private static let groups: [(tag: String, labels: [String])] = [
        ("date", ["release date", "release", "released", "date", "publish date", "published", "upload date"]),
        ("artist", ["actress", "actresses", "actor", "actors", "cast", "starring", "performer", "performers"]),
        ("genre", ["genre", "genres", "category", "categories"]),
        ("album", ["maker", "studio", "label", "publisher", "producer"]),
        ("episode_id", ["code", "id", "product code", "content id"]),
    ]

    /// FFmpeg `-metadata key=value` pairs for a record.
    static func metadata(for record: DownloadRecord) -> [(String, String)] {
        var result: [(String, String)] = []
        if let title = record.videoTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            result.append(("title", title))
        }
        let details = (record.details ?? [:])
            .map { ($0.key.trimmingCharacters(in: .whitespaces), $0.value.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.0.isEmpty && !$0.1.isEmpty }
            .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }

        for group in groups {
            var values: [String] = []
            for (label, value) in details where group.labels.contains(label.lowercased()) {
                for part in value.components(separatedBy: ",") {
                    let name = part.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty && !values.contains(name) { values.append(name) }
                }
            }
            if !values.isEmpty { result.append((group.tag, values.joined(separator: ", "))) }
        }

        var lines = details.map { "\($0.0): \($0.1)" }
        if let page = record.pageURL, !page.isEmpty { lines.append("Source: \(page)") }
        if !lines.isEmpty {
            let text = lines.joined(separator: "\n")
            result.append(("comment", text))
            result.append(("description", text))
        }
        return result
    }

    // MARK: Tagging

    /// Tags the file in place. Returns a warning to show if something couldn't be added
    /// (the download itself is still complete).
    func tag(_ file: URL, record: DownloadRecord) async -> String? {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("cascade-tag-\(record.id.uuidString)", isDirectory: true)
        try? fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        var warning: String?
        var poster: URL?
        if let posterString = record.posterURL, let posterURL = URL(string: posterString) {
            do {
                poster = try await downloadPoster(posterURL, record: record, to: workDir)
            } catch {
                warning = "Saved without the poster image (\(error.localizedDescription))."
            }
        }

        let ext = file.pathExtension.lowercased()
        let tagged = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).tagging.\(ext)")
        try? fm.removeItem(at: tagged)

        var args = ["-hide_banner", "-nostats", "-loglevel", "warning", "-y", "-i", file.path]
        if let poster {
            // Cover first, so its output index is always 0.
            args += ["-i", poster.path, "-map", "1:v:0", "-map", "0:V?", "-map", "0:a?",
                     "-c", "copy", "-c:0", "mjpeg", "-disposition:0", "attached_pic"]
        } else {
            args += ["-map", "0:V?", "-map", "0:a?", "-c", "copy"]
        }
        for (key, value) in Self.metadata(for: record) {
            args += ["-metadata", "\(key)=\(value)"]
        }
        if ext == "mp3" {
            args += ["-id3v2_version", "3", "-f", "mp3"]
        } else {
            args += ["-movflags", "+faststart", "-f", "mp4"]
        }
        args.append(tagged.path)

        let result = await run(args)
        switch result {
        case .success:
            do {
                _ = try fm.replaceItemAt(file, withItemAt: tagged)
                return warning
            } catch {
                try? fm.removeItem(at: tagged)
                return "Couldn't save the title and details into the file (\(error.localizedDescription))."
            }
        case .failure(let error):
            try? fm.removeItem(at: tagged)
            return "Couldn't save the title and details into the file (\(error.localizedDescription))."
        }
    }

    private func downloadPoster(_ url: URL, record: DownloadRecord, to dir: URL) async throws -> URL {
        var request = RequestBuilder.request(for: url, record: record)
        // Cookies belong to the stream's site and may not apply to the image host.
        if url.host != URL(string: record.url)?.host { request.setValue(nil, forHTTPHeaderField: "Cookie") }
        request.setValue("image/avif,image/webp,image/png,image/jpeg,*/*", forHTTPHeaderField: "Accept")
        let (temp, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temp) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DownloadError.httpStatus(http.statusCode)
        }
        if let mime = response.mimeType?.lowercased(), !mime.hasPrefix("image/"), mime != "application/octet-stream" {
            throw DownloadError.other("the poster link isn't an image")
        }
        let destination = dir.appendingPathComponent("poster")
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        return destination
    }

    private func run(_ args: [String]) async -> Result<Void, Error> {
        await withCheckedContinuation { continuation in
            let tagLog = logURL?.deletingPathExtension().appendingPathExtension("tags.log")
            let job = FFmpegJob(executable: ffmpeg, arguments: args, logURL: tagLog)
            var finished = false
            // The closure holds the job until ffmpeg exits; clearing it afterwards releases it.
            job.onFinish = { result in
                guard !finished else { return }
                finished = true
                job.onFinish = nil
                continuation.resume(returning: result)
            }
            do {
                try job.start()
            } catch {
                finished = true
                job.onFinish = nil
                continuation.resume(returning: .failure(error))
            }
        }
    }
}
