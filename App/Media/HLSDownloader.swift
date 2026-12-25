import Foundation

/// Downloads an on-demand HLS stream with Cascade's own HTTP stack (the same one that
/// fetched the playlist successfully), several segments at a time, the way IDM does.
///
/// It rewrites the playlists to point at the local files and returns the local playlist;
/// FFmpeg then only reads local files to decrypt (AES-128) and merge them. This avoids
/// servers that accept browsers and URLSession but block FFmpeg's own HTTP client, and
/// it makes stream downloads faster and resumable (finished segments are kept). Every
/// connection is separate (see SegmentFetcher), and stuck ones are replaced.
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
    /// Segments still to fetch, last one first.
    private var waiting: [Pending] = []
    /// Connections fetching a segment right now.
    private var busy = 0
    /// The server has sent some of the stream, so a 403 isn't about access to it.
    private var anyArrived = false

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

    /// A segment waiting to be fetched, with what earlier attempts achieved.
    private struct Pending {
        let job: Job
        var partial = SegmentFetcher.Partial()
        /// Failures in a row without receiving anything.
        var attempts = 0
        /// Bytes the whole download had received when this segment was last refused.
        var bytesWhenRefused: Int64 = -1

        var partFile: URL { job.file.appendingPathExtension("part") }
    }

    private func download(_ jobs: [Job]) async throws {
        let fm = FileManager.default
        // Finished files are kept between attempts, so a resumed download skips them.
        let pending = jobs.filter { !fm.fileExists(atPath: $0.file.path) }
        let existingBytes = jobs.filter { fm.fileExists(atPath: $0.file.path) }.reduce(Int64(0)) { sum, job in
            sum + ((try? fm.attributesOfItem(atPath: job.file.path)[.size] as? Int64) ?? 0)
        }
        lock.withLock {
            total = jobs.count
            completed = jobs.count - pending.count
            bytes = existingBytes
            waiting = pending.reversed().map { Pending(job: $0) }
            busy = 0
        }
        report(force: true)

        let fetchers = (0..<min(connections, pending.count)).map { _ in
            SegmentFetcher(limiter: limiter) { [weak self] count in self?.received(count) }
        }
        defer { fetchers.forEach { $0.invalidate() } }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for fetcher in fetchers {
                group.addTask { try await self.work(with: fetcher) }
            }
            let watchdog = Task { await self.replaceStalled(fetchers) }
            defer { watchdog.cancel() }
            try await group.waitForAll()
        }
        report(force: true)
    }

    /// Fetches waiting segments over one connection until none are left.
    private func work(with fetcher: SegmentFetcher) async throws {
        while var item = lock.withLock({ () -> Pending? in
            guard let next = waiting.popLast() else { return nil }
            busy += 1
            return next
        }) {
            try Task.checkCancellation()
            let before = item.partial.received
            var failure: Error?
            do {
                let request = RequestBuilder.request(for: item.job.url, record: record)
                try await fetcher.fetch(request, range: item.job.range, to: item.partFile, partial: &item.partial)
                try? FileManager.default.removeItem(at: item.job.file)
                try FileManager.default.moveItem(at: item.partFile, to: item.job.file)
            } catch {
                failure = error
            }
            let others = lock.withLock { () -> Int in
                busy -= 1
                if failure == nil { completed += 1 }
                return busy
            }
            guard let failure else {
                report()
                continue
            }

            if Task.isCancelled { throw CancellationError() }
            if case DownloadError.notRangeable = failure { throw failure }

            var delay: Double
            if case DownloadError.httpStatus(let code) = failure, [403, 429, 503, 509].contains(code), others > 0,
               code != 403 || lock.withLock({ anyArrived }) {
                // Probably too many connections for this server. Leave the segment to the
                // others and rest this connection. It only counts as a failure if nothing
                // at all has arrived since the last refusal (or for 403, always).
                let now = lock.withLock { bytes }
                if code == 403 || now <= item.bytesWhenRefused { item.attempts += 1 }
                item.bytesWhenRefused = now
                delay = 2
            } else {
                if case DownloadError.httpStatus(let code) = failure,
                   (400..<500).contains(code), ![408, 416, 429].contains(code) { throw failure }
                // Any progress means the server is alive, just slow or dropping connections.
                item.attempts = item.partial.received > before ? 0 : item.attempts + 1
                delay = item.attempts == 0 ? 0.3 : min(20, pow(2, Double(item.attempts - 1)))
            }
            if item.attempts > maxRetries { throw failure }
            let retry = item
            lock.withLock { waiting.append(retry) }
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    /// Replaces connections that have slowed to a trickle while the others are fine.
    private func replaceStalled(_ fetchers: [SegmentFetcher]) async {
        struct Key: Hashable { let fetcher: Int, generation: Int }
        var detector = StallDetector<Key>(connections: fetchers.count, total: lock.withLock { bytes })
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(StallDetector<Key>.interval * 1_000_000_000))
            let total = lock.withLock { bytes }
            if limiter.isLimited { detector.reset(total: total); continue } // slow on purpose
            var counts: [Key: Int64] = [:]
            for (index, fetcher) in fetchers.enumerated() {
                if let activity = fetcher.activity {
                    counts[Key(fetcher: index, generation: activity.generation)] = activity.bytes
                }
            }
            for key in detector.check(counts, total: total) {
                fetchers[key.fetcher].reconnect(generation: key.generation)
            }
        }
    }

    private func received(_ count: Int64) {
        lock.withLock {
            bytes += count
            anyArrived = true
        }
        report()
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
