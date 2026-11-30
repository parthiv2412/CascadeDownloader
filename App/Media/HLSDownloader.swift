import Foundation

/// Downloads an on-demand HLS stream with Cascade's own HTTP stack (the same one that
/// fetched the playlist successfully), several segments at a time, the way IDM does.
///
/// It rewrites the playlists to point at the local files and returns the local playlist;
/// FFmpeg then only reads local files to decrypt (AES-128) and merge them. This avoids
/// servers that accept browsers and URLSession but block FFmpeg's own HTTP client, and
/// it makes stream downloads faster and resumable (finished segments are kept).
final class HLSDownloader {
    struct Progress {
        var completed: Int
        var total: Int
        var bytes: Int64
    }

    struct Job {
        let url: URL
        let file: URL
        /// Byte range for playlists that use #EXT-X-BYTERANGE.
        let range: ClosedRange<Int64>?
    }

    /// Called on the main queue.
    var onProgress: ((Progress) -> Void)?

    private let record: DownloadRecord
    private let workDir: URL
    private let connections: Int
    private let maxRetries: Int
    private let limiter: SpeedLimiter
    private let session: URLSession

    private let lock = NSLock()
    private var completed = 0
    private var total = 0
    private var bytes: Int64 = 0
    private var lastReport = Date.distantPast

    init(record: DownloadRecord, workDir: URL, connections: Int, maxRetries: Int, limiter: SpeedLimiter) {
        self.record = record
        self.workDir = workDir
        self.connections = max(1, min(32, connections))
        self.maxRetries = max(1, maxRetries)
        self.limiter = limiter

        let config = URLSessionConfiguration.default
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = self.connections
        session = URLSession(configuration: config)
    }

    deinit {
        session.invalidateAndCancel()
    }

    // MARK: - Entry point

    /// Downloads everything and returns the local playlist to hand to FFmpeg.
    func run(audioOnly: Bool) async throws -> URL {
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        guard let url = URL(string: record.url) else { throw DownloadError.badURL }
        let (text, base) = try await fetchText(url)

        var jobs: [Job] = []
        let output: URL

        if text.contains("#EXT-X-STREAM-INF") {
            let choice = Self.chooseRenditions(master: text, base: base)

            var audioName: String?
            if let audio = choice.audio {
                let (audioText, audioBase) = try await fetchText(audio)
                let result = try localize(audioText, base: audioBase, name: "audio")
                audioName = result.playlist
                jobs += result.jobs
            }

            if audioOnly, let audioName {
                // Separate audio track: no need to download the video at all.
                output = workDir.appendingPathComponent(audioName)
            } else {
                guard let video = choice.video else {
                    throw DownloadError.other("The stream's master playlist has no playable variant.")
                }
                let (videoText, videoBase) = try await fetchText(video)
                let result = try localize(videoText, base: videoBase, name: "video")
                jobs += result.jobs
                if let audioName {
                    output = try writeMaster(video: result.playlist, audio: audioName, bandwidth: choice.bandwidth)
                } else {
                    output = workDir.appendingPathComponent(result.playlist)
                }
            }
        } else {
            let result = try localize(text, base: base, name: "video")
            jobs = result.jobs
            output = workDir.appendingPathComponent(result.playlist)
        }

        guard !jobs.isEmpty else { throw DownloadError.other("The playlist doesn't list any segments.") }
        try await download(jobs)
        return output
    }

    // MARK: - Playlists

    private func fetchText(_ url: URL) async throws -> (String, URL) {
        let request = RequestBuilder.request(for: url, record: record)
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DownloadError.httpStatus(http.statusCode)
        }
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}").union(.whitespacesAndNewlines))
        guard text.hasPrefix("#EXTM3U") else {
            throw DownloadError.other("The server didn't return an HLS playlist.")
        }
        return (text, response.url ?? url)
    }

    /// Picks the highest-bandwidth variant and the audio rendition it refers to.
    static func chooseRenditions(master: String, base: URL) -> (video: URL?, audio: URL?, bandwidth: Int) {
        let lines = master.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }

        var audioGroups: [String: [(url: URL, isDefault: Bool)]] = [:]
        for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
            let attrs = attributes(of: line)
            guard attrs["TYPE"] == "AUDIO", let group = attrs["GROUP-ID"],
                  let uri = attrs["URI"], let url = URL(string: uri, relativeTo: base)?.absoluteURL else { continue }
            audioGroups[group, default: []].append((url, attrs["DEFAULT"] == "YES"))
        }

        var best: (bandwidth: Int, url: URL, audioGroup: String?)?
        for (i, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF") {
            let attrs = attributes(of: line)
            let bandwidth = Int(attrs["BANDWIDTH"] ?? "") ?? 0
            guard let uri = lines[(i + 1)...].first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                  let url = URL(string: uri, relativeTo: base)?.absoluteURL else { continue }
            if best == nil || bandwidth > best!.bandwidth {
                best = (bandwidth, url, attrs["AUDIO"])
            }
        }

        var audio: URL?
        if let group = best?.audioGroup, let options = audioGroups[group] {
            audio = (options.first(where: { $0.isDefault }) ?? options.first)?.url
        }
        return (best?.url, audio, best?.bandwidth ?? 0)
    }

    /// Rewrites a media playlist to local file names and lists what to download.
    private func localize(_ text: String, base: URL, name: String) throws -> (playlist: String, jobs: [Job]) {
        var out: [String] = []
        var jobs: [Job] = []
        var segmentIndex = 0
        var initIndex = 0
        var keyNames: [String: String] = [:]
        var pendingRange: (length: Int64, offset: Int64?)?
        var rangeEnds: [String: Int64] = [:]

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingRange = Self.parseByteRange(String(line.dropFirst("#EXT-X-BYTERANGE:".count)))
                continue // segments become separate local files
            }

            if line.hasPrefix("#EXT-X-KEY") || line.hasPrefix("#EXT-X-MAP") {
                let attrs = Self.attributes(of: line)
                guard let uri = attrs["URI"], let remote = URL(string: uri, relativeTo: base)?.absoluteURL else {
                    out.append(line) // e.g. METHOD=NONE
                    continue
                }
                var newLine: String
                if line.hasPrefix("#EXT-X-KEY") {
                    let local = keyNames[remote.absoluteString] ?? "\(name)_key\(keyNames.count).key"
                    if keyNames[remote.absoluteString] == nil {
                        keyNames[remote.absoluteString] = local
                        jobs.append(Job(url: remote, file: workDir.appendingPathComponent(local), range: nil))
                    }
                    newLine = line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(local)\"")
                } else {
                    let local = "\(name)_init\(initIndex).mp4"
                    initIndex += 1
                    var range: ClosedRange<Int64>?
                    if let byteRange = attrs["BYTERANGE"], let parsed = Self.parseByteRange(byteRange) {
                        let start = parsed.offset ?? 0
                        range = start...(start + parsed.length - 1)
                        newLine = line
                            .replacingOccurrences(of: ",BYTERANGE=\"\(byteRange)\"", with: "")
                            .replacingOccurrences(of: "BYTERANGE=\"\(byteRange)\",", with: "")
                    } else {
                        newLine = line
                    }
                    jobs.append(Job(url: remote, file: workDir.appendingPathComponent(local), range: range))
                    newLine = newLine.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(local)\"")
                }
                out.append(newLine)
                continue
            }

            if line.hasPrefix("#") {
                out.append(line)
                continue
            }

            // A segment URI.
            guard let remote = URL(string: line, relativeTo: base)?.absoluteURL else { continue }
            let local = "\(name)_\(String(format: "%05d", segmentIndex)).\(Self.segmentExtension(remote))"
            segmentIndex += 1

            var range: ClosedRange<Int64>?
            if let pending = pendingRange {
                let key = remote.absoluteString
                let start = pending.offset ?? rangeEnds[key] ?? 0
                range = start...(start + pending.length - 1)
                rangeEnds[key] = start + pending.length
                pendingRange = nil
            }
            jobs.append(Job(url: remote, file: workDir.appendingPathComponent(local), range: range))
            out.append(local)
        }

        let playlistName = "\(name).m3u8"
        try (out.joined(separator: "\n") + "\n")
            .write(to: workDir.appendingPathComponent(playlistName), atomically: true, encoding: .utf8)
        return (playlistName, jobs)
    }

    private func writeMaster(video: String, audio: String, bandwidth: Int) throws -> URL {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="audio",DEFAULT=YES,AUTOSELECT=YES,URI="\(audio)"
        #EXT-X-STREAM-INF:BANDWIDTH=\(max(1, bandwidth)),AUDIO="aud"
        \(video)

        """
        let url = workDir.appendingPathComponent("master.m3u8")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Parses an HLS attribute list: `A=1,B="x,y",C=z` → ["A": "1", "B": "x,y", "C": "z"].
    static func attributes(of line: String) -> [String: String] {
        guard let colon = line.firstIndex(of: ":") else { return [:] }
        var result: [String: String] = [:]
        var key = ""
        var value = ""
        var readingKey = true
        var inQuotes = false
        for ch in line[line.index(after: colon)...] {
            if readingKey {
                if ch == "=" { readingKey = false } else if ch != "," { key.append(ch) }
            } else if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                result[key.trimmingCharacters(in: .whitespaces)] = value
                key = ""
                value = ""
                readingKey = true
            } else {
                value.append(ch)
            }
        }
        if !key.isEmpty { result[key.trimmingCharacters(in: .whitespaces)] = value }
        return result
    }

    /// "1000@200" → (1000, 200); "1000" → (1000, nil)
    static func parseByteRange(_ text: String) -> (length: Int64, offset: Int64?)? {
        let parts = text.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")).split(separator: "@")
        guard let first = parts.first, let length = Int64(first), length > 0 else { return nil }
        let offset = parts.count > 1 ? Int64(parts[1]) : nil
        return (length, offset)
    }

    /// Keeps real media extensions; anything else (.html, .jpg, none…) is stored as .ts.
    static func segmentExtension(_ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        return ["ts", "m4s", "mp4", "m4v", "m4a", "aac", "mp3", "cmfv", "cmfa", "webm"].contains(ext) ? ext : "ts"
    }

    // MARK: - Downloading

    private func download(_ jobs: [Job]) async throws {
        let fm = FileManager.default
        // Finished files are kept between attempts, so a resumed download skips them.
        let pending = jobs.filter { !fm.fileExists(atPath: $0.file.path) }
        let alreadyDone = jobs.count - pending.count
        let existingBytes = jobs.filter { fm.fileExists(atPath: $0.file.path) }.reduce(Int64(0)) { sum, job in
            sum + ((try? fm.attributesOfItem(atPath: job.file.path)[.size] as? Int64) ?? 0)
        }
        lock.lock()
        total = jobs.count
        completed = alreadyDone
        bytes = existingBytes
        lock.unlock()
        report(force: true)

        try await withThrowingTaskGroup(of: Void.self) { group in
            var iterator = pending.makeIterator()
            for _ in 0..<min(connections, pending.count) {
                if let job = iterator.next() {
                    group.addTask { try await self.fetch(job) }
                }
            }
            while try await group.next() != nil {
                if let job = iterator.next() {
                    group.addTask { try await self.fetch(job) }
                }
            }
        }
        report(force: true)
    }

    private func fetch(_ job: Job) async throws {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                var request = RequestBuilder.request(for: job.url, record: record)
                if let range = job.range {
                    request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
                }
                let (temp, response) = try await session.download(for: request)
                defer { try? FileManager.default.removeItem(at: temp) }

                if let http = response as? HTTPURLResponse {
                    if !(200..<300).contains(http.statusCode) {
                        throw DownloadError.httpStatus(http.statusCode)
                    }
                    if job.range != nil && http.statusCode != 206 {
                        throw DownloadError.notRangeable
                    }
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? Int64) ?? 0
                try? FileManager.default.removeItem(at: job.file)
                try FileManager.default.moveItem(at: temp, to: job.file)

                lock.lock()
                completed += 1
                bytes += size
                lock.unlock()
                report()

                let delay = limiter.delay(for: Int(size))
                if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                return
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if case DownloadError.httpStatus(let code) = error, (400..<500).contains(code), code != 408, code != 429 {
                    throw error
                }
                if case DownloadError.notRangeable = error { throw error }
                attempt += 1
                if attempt > maxRetries { throw error }
                let backoff = min(20.0, pow(2.0, Double(attempt - 1)))
                try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
        }
    }

    private func report(force: Bool = false) {
        lock.lock()
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) > 0.25 else { lock.unlock(); return }
        lastReport = now
        let progress = Progress(completed: completed, total: total, bytes: bytes)
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.onProgress?(progress) }
    }
}
