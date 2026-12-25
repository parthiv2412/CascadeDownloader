import Foundation

enum FFmpegLocator {
    /// Order: user override → copy bundled inside the app → Homebrew (Apple silicon, Intel).
    static func find(override: String) -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(exeDir.appendingPathComponent("ffmpeg").path)
        }
        #if !APPSTORE
        // The sandboxed App Store build can only run the FFmpeg signed inside the app.
        if !override.isEmpty { candidates.insert((override as NSString).expandingTildeInPath, at: 0) }
        candidates += ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        #endif
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }
}

/// Which optional HLS demuxer options the installed ffmpeg understands.
///
/// FFmpeg 7.1.1+/8.x added `extension_picky` (on by default): it refuses HLS segments whose
/// file extension doesn't match their content (e.g. `.html`, `.jpg`, `.bin`, `.cmfv`, or no
/// extension), which many real sites use. Older builds don't know the option and fail if it's
/// passed, so we ask the binary what it supports.
enum FFmpegCapabilities {
    private static var cache: [String: Set<String>] = [:]
    private static let lock = NSLock()

    static func hlsOptions(for executable: URL) -> Set<String> {
        lock.lock()
        if let cached = cache[executable.path] { lock.unlock(); return cached }
        lock.unlock()

        var found = Set<String>()
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-hide_banner", "-h", "demuxer=hls"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        if (try? process.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self)
            for name in ["allowed_extensions", "allowed_segment_extensions", "extension_picky"]
            where text.contains("-\(name) ") {
                found.insert(name)
            }
        }
        lock.lock(); cache[executable.path] = found; lock.unlock()
        return found
    }
}

/// Runs one ffmpeg process and reports progress parsed from `-progress pipe:1`.
final class FFmpegJob {
    struct Progress {
        var seconds: Double
        var bytes: Int64
        var duration: Double?
    }

    var onProgress: ((Progress) -> Void)?
    var onFinish: ((Result<Void, Error>) -> Void)?

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private var stdoutBuffer = ""
    private var stderrTail: [String] = []
    private var stderrBuffer = ""
    private var duration: Double?
    private var current = Progress(seconds: 0, bytes: 0, duration: nil)
    private var stopRequested = false
    private var cancelled = false
    private var logHandle: FileHandle?

    /// - Parameter logURL: where to write ffmpeg's full console output (for "Show FFmpeg Log").
    init(executable: URL, arguments: [String], logURL: URL? = nil) {
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        if let logURL {
            let fm = FileManager.default
            try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: logURL.path, contents: nil)
            logHandle = try? FileHandle(forWritingTo: logURL)
            // Log the command (minus header values, which can hold cookies).
            var shown: [String] = []
            var hideNext = false
            for arg in arguments {
                shown.append(hideNext ? "<hidden>" : arg)
                hideNext = arg == "-headers"
            }
            let line = "$ \(executable.path) " + shown.map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ") + "\n\n"
            try? logHandle?.write(contentsOf: Data(line.utf8))
        }
    }

    func start() throws {
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            self?.consumeStdout(text)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            self?.consumeStderr(text)
        }
        process.terminationHandler = { [weak self] proc in
            guard let self else { return }
            self.stdoutPipe.fileHandleForReading.readabilityHandler = nil
            self.stderrPipe.fileHandleForReading.readabilityHandler = nil
            // The reason for a failure is often in the last lines, which may not have been read yet.
            if let rest = try? self.stderrPipe.fileHandleForReading.readToEnd(), !rest.isEmpty {
                self.consumeStderr(String(decoding: rest, as: UTF8.self))
            }
            let result: Result<Void, Error>
            self.lock.lock()
            let stopped = self.stopRequested
            let cancelled = self.cancelled
            let tail = Self.summarize(self.stderrTail)
            try? self.logHandle?.write(contentsOf: Data("\n[exit code \(proc.terminationStatus)]\n".utf8))
            try? self.logHandle?.close()
            self.logHandle = nil
            self.lock.unlock()
            if cancelled {
                result = .failure(DownloadError.cancelled)
            } else if proc.terminationStatus == 0 || (stopped && proc.terminationReason == .exit) {
                result = .success(())
            } else {
                result = .failure(DownloadError.ffmpegFailed(tail.isEmpty ? "exit code \(proc.terminationStatus)" : tail))
            }
            DispatchQueue.main.async { self.onFinish?(result) }
        }
        try process.run()
    }

    /// Asks ffmpeg to finish writing the file and exit (like pressing "q").
    func finishGracefully() {
        lock.lock(); stopRequested = true; lock.unlock()
        if let data = "q\n".data(using: .utf8) {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
        }
        // If it hasn't exited after 10 s, interrupt it; SIGINT still finalizes the file.
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.process.isRunning else { return }
            self.process.interrupt()
        }
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        if process.isRunning { process.terminate() }
    }

    private func consumeStdout(_ text: String) {
        lock.lock()
        stdoutBuffer += text
        var lines = stdoutBuffer.components(separatedBy: "\n")
        stdoutBuffer = lines.removeLast()
        var report: Progress?
        for line in lines {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "out_time_us", "out_time_ms":
                // Despite the name, out_time_ms is also microseconds.
                if let us = Double(parts[1]) { current.seconds = max(0, us / 1_000_000) }
            case "total_size":
                if let b = Int64(parts[1]) { current.bytes = b }
            case "progress":
                current.duration = duration
                report = current
            default:
                break
            }
        }
        lock.unlock()
        if let report {
            DispatchQueue.main.async { [weak self] in self?.onProgress?(report) }
        }
    }

    /// The most useful lines for the error message: ffmpeg's error lines if any, else the last lines.
    static func summarize(_ lines: [String]) -> String {
        let errors = lines.filter {
            let l = $0.lowercased()
            return l.contains("error") || l.contains("not in allowed") || l.contains("mismatches")
                || l.contains("forbidden") || l.contains("not found") || l.contains("invalid")
        }
        let chosen = errors.isEmpty ? Array(lines.suffix(3)) : Array(errors.suffix(3))
        return chosen.joined(separator: " — ")
    }

    private func consumeStderr(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        try? logHandle?.write(contentsOf: Data(text.utf8))
        stderrBuffer += text
        var lines = stderrBuffer.components(separatedBy: .newlines)
        stderrBuffer = lines.removeLast()
        for line in lines where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            if duration == nil, let range = line.range(of: "Duration: ") {
                let value = line[range.upperBound...].prefix(11) // HH:MM:SS.cc
                duration = Self.parseTimestamp(String(value))
            }
            stderrTail.append(line.trimmingCharacters(in: .whitespaces))
            if stderrTail.count > 40 { stderrTail.removeFirst() }
        }
    }

    static func parseTimestamp(_ value: String) -> Double? {
        let parts = value.split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }
}

extension FFmpegJob {
    /// Runs ffmpeg to completion. Cancelling the calling task stops ffmpeg.
    static func run(executable: URL, arguments: [String], logURL: URL? = nil) async -> Result<Void, Error> {
        let job = FFmpegJob(executable: executable, arguments: arguments, logURL: logURL)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, Error>, Never>) in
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
        } onCancel: {
            job.cancel()
        }
    }
}

enum FFmpegArguments {
    /// Arguments that make ffmpeg send the same headers the browser used.
    /// - Parameter hlsOptions: from `FFmpegCapabilities.hlsOptions`, only for HLS input.
    static func input(url: String, record: DownloadRecord, isNetwork: Bool, hlsOptions: Set<String>? = nil) -> [String] {
        var args: [String] = []
        if isNetwork {
            if let ua = record.userAgent, !ua.isEmpty { args += ["-user_agent", ua] }
            var headers = ""
            if let referrer = record.referrer, !referrer.isEmpty {
                headers += "Referer: \(referrer)\r\n"
                if let origin = RequestBuilder.origin(of: referrer) { headers += "Origin: \(origin)\r\n" }
            }
            if let cookies = record.cookies, !cookies.isEmpty { headers += "Cookie: \(cookies)\r\n" }
            if !headers.isEmpty { args += ["-headers", headers] }
            // -icy 0: don't send "Icy-MetaData: 1", which some CDNs reject with 403.
            args += ["-icy", "0", "-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_on_network_error", "1", "-reconnect_delay_max", "10"]
        }
        if let hls = hlsOptions {
            // Accept segments with any file name (see FFmpegCapabilities).
            if hls.contains("extension_picky") { args += ["-extension_picky", "0"] }
            if hls.contains("allowed_segment_extensions") { args += ["-allowed_segment_extensions", "ALL"] }
            if hls.contains("allowed_extensions") { args += ["-allowed_extensions", "ALL"] }
        }
        args += ["-i", url]
        return args
    }

    static func common() -> [String] {
        ["-hide_banner", "-nostats", "-loglevel", "info", "-y", "-progress", "pipe:1"]
    }

    /// Output options for saving video (remux, no re-encode) or audio only (encode).
    /// Subtitle and data tracks (WebVTT, timed ID3) are dropped: MP4 can't hold them as-is.
    static func output(record: DownloadRecord, live: Bool, to path: String) -> [String] {
        if record.audioOnly {
            switch record.audioFormat {
            case .m4a: return ["-vn", "-sn", "-dn", "-c:a", "aac", "-b:a", "192k", "-f", "mp4", path]
            case .mp3: return ["-vn", "-sn", "-dn", "-c:a", "libmp3lame", "-q:a", "2", "-f", "mp3", path]
            }
        }
        let flags = live ? "+frag_keyframe+empty_moov+default_base_moof" : "+faststart"
        return ["-sn", "-dn", "-c", "copy", "-movflags", flags, "-f", "mp4", path]
    }
}
