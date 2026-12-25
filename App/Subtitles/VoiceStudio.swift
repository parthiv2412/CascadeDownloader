#if !APPSTORE
import AppKit
import Foundation

/// Talks to the VoiceStudio app (voicestudio.sh) on this Mac, which makes the English voices.
/// VoiceStudio runs a small server that only this Mac can reach; Cascade sends it a video's audio
/// and subtitles and gets a dubbed soundtrack back. Nothing leaves the computer.
///
/// VoiceStudio is a separate program (AGPL-3.0). None of its code is included here.
struct VoiceStudio {
    static let bundleID = "com.voicestudio.desktop"
    // An IP address, so App Transport Security allows plain HTTP.
    static let base = URL(string: "http://127.0.0.1:3900")!

    static var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    struct Voice: Decodable, Identifiable, Hashable {
        let id: String
        let name: String
    }

    /// The `voice` that copies the people in the video. Off unless the user turns it on (see DubConsent).
    static let copySpeakers = "copy-speakers"
    /// The voice that comes with VoiceStudio.
    static let includedVoice = "demo0001"

    /// One line VoiceStudio should speak.
    private struct Line: Encodable {
        let start: Double
        let end: Double
        let text: String
        let profile_id: String
    }

    private struct DubRequest: Encodable {
        let segments: [Line]
        let segment_ids: [String]
        let language = "English"
        let language_code = "en"
        // Speak at a natural pace, use the pause after a line if it runs long, and only then
        // speed the line up. Never changes the length of the video.
        let timing_strategy = "concise"
        let auto_fit_overflow = true
    }

    // MARK: - Starting

    private struct Health: Decodable { let status: String }

    static func isReady() async -> Bool {
        var request = URLRequest(url: base.appendingPathComponent("health"))
        request.timeoutInterval = 5
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return (try? JSONDecoder().decode(Health.self, from: data))?.status == "ok"
    }

    /// Opens VoiceStudio in the background if needed and waits until it can take work.
    static func start() async throws {
        if await isReady() { return }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw SubtitleError("Dubbing needs the free VoiceStudio app. Install it from voicestudio.sh, open it once, then try again.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        let deadline = Date().addingTimeInterval(240)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            if await isReady() { return }
        }
        throw SubtitleError("VoiceStudio didn't finish starting. Open it, wait until its window is ready, then try again.")
    }

    static func voices() async throws -> [Voice] {
        try JSONDecoder().decode([Voice].self, from: try await send(URLRequest(url: base.appendingPathComponent("profiles"))))
    }

    /// The saved voice to use: the chosen one, or the one that comes with VoiceStudio if none was chosen.
    private static func savedVoice(_ choice: String) async throws -> String {
        let all = try await voices()
        if !choice.isEmpty {
            guard all.contains(where: { $0.id == choice }) else {
                throw SubtitleError("The voice chosen in Settings → Subtitles is no longer in VoiceStudio. Choose another one there.")
            }
            return choice
        }
        guard let voice = all.first(where: { $0.id == includedVoice }) ?? all.first else {
            throw SubtitleError("VoiceStudio has no saved voices. Make one in VoiceStudio, then choose it in Settings → Subtitles.")
        }
        return voice.id
    }

    // MARK: - Dubbing

    /// Makes an English soundtrack: English speech over the original music and background sounds.
    /// - Parameters:
    ///   - audio: the video's original sound (.m4a).
    ///   - source: the lines as spoken; only used with `copySpeakers`.
    ///   - english: the lines to speak.
    ///   - voice: a saved VoiceStudio voice, `copySpeakers`, or empty for VoiceStudio's included voice.
    /// - Returns: a temporary .wav as long as `audio`. The caller deletes it.
    static func dub(audio: URL, source: [Cue], language: String, english: [Cue], voice: String,
                    stage: @escaping @MainActor (String, Double?) -> Void) async throws -> URL {
        let job = String(UUID().uuidString.lowercased().prefix(13))
        var running: String?
        do {
            let voice = voice == copySpeakers ? voice : try await savedVoice(voice)
            await stage("Separating speech from background sound", nil)
            let prep = try await upload(audio: audio, job: job, language: language)
            running = prep
            var duration = 0.0
            try await follow(prep) { event in
                if let d = event["duration"] as? Double { duration = d }
                if event["type"] as? String == "demucs_progress", let percent = event["percent"] as? Double {
                    stage("Separating speech from background sound", percent / 100)
                }
            }

            let spoken = tidy(source, duration: duration)
            let wanted = tidy(english, duration: duration)
            guard !spoken.isEmpty, !wanted.isEmpty else { throw SubtitleError("There are no lines to speak in the subtitles.") }

            let request = try await makeRequest(job: job, spoken: spoken, wanted: wanted, voice: voice)
            var generate = URLRequest(url: base.appendingPathComponent("dub/generate/\(job)"))
            generate.httpMethod = "POST"
            generate.setValue("application/json", forHTTPHeaderField: "content-type")
            generate.httpBody = try JSONEncoder().encode(request)
            generate.timeoutInterval = 600
            await stage("Speaking English", 0)
            let task = try JSONDecoder().decode(TaskReply.self, from: try await send(generate)).task_id
            running = task
            try await follow(task) { event in
                switch event["type"] as? String {
                case "segment_ready", "progress":
                    if let current = event["current"] as? Double, let total = event["total"] as? Double, total > 0 {
                        stage("Speaking English", current / total)
                    }
                case "assembling": stage("Mixing the English soundtrack", nil)
                default: break
                }
            }
            running = nil

            await stage("Mixing the English soundtrack", nil)
            var parts = URLComponents(url: base.appendingPathComponent("dub/download-audio/\(job)"), resolvingAgainstBaseURL: false)!
            parts.queryItems = [URLQueryItem(name: "lang", value: "en"), URLQueryItem(name: "preserve_bg", value: "true")]
            var download = URLRequest(url: parts.url!)
            download.timeoutInterval = 3600
            let (file, response) = try await URLSession.shared.download(for: download)
            let wav = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-dub-\(job).wav")
            try? FileManager.default.removeItem(at: wav)
            try FileManager.default.moveItem(at: file, to: wav)
            do {
                try check(response, body: { (try? Data(contentsOf: wav)) ?? Data() })
            } catch {
                try? FileManager.default.removeItem(at: wav)
                throw error
            }
            cleanUp(job: job, task: nil)
            return wav
        } catch {
            cleanUp(job: job, task: running)
            if Task.isCancelled { throw CancellationError() }
            if let e = error as? URLError {
                throw SubtitleError("Lost the connection to VoiceStudio (\(e.localizedDescription)). Make sure it's open, then try again.")
            }
            throw error
        }
    }

    /// In order, not overlapping, inside the audio, and only lines with words in them (no "♪" or "[Music]").
    static func tidy(_ cues: [Cue], duration: Double) -> [Cue] {
        let sorted = cues.sorted { $0.start < $1.start }.compactMap { cue -> Cue? in
            var cue = cue
            cue.text = cue.text
                .replacingOccurrences(of: "<[^>]+>|\\[[^\\]]*\\]", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            return cue.text.contains(where: { $0.isLetter || $0.isNumber }) ? cue : nil
        }
        var out: [Cue] = []
        for (i, cue) in sorted.enumerated() {
            var cue = cue
            if i + 1 < sorted.count { cue.end = min(cue.end, sorted[i + 1].start) }
            if duration > 0 { cue.end = min(cue.end, duration) }
            if cue.end - cue.start >= 0.1 { out.append(cue) }
        }
        return out
    }

    private struct ImportReply: Decodable {
        struct Segment: Decodable {
            let id: Int
            let start: Double
            let end: Double
            let profile_id: String?
        }
        let segments: [Segment]
    }

    /// With a saved voice, every line uses it. With `copySpeakers`: gives VoiceStudio the original lines (it cuts a voice sample from each), then pairs every
    /// English line with the original line spoken at that moment, so it's said in that voice.
    private static func makeRequest(job: String, spoken: [Cue], wanted: [Cue], voice: String) async throws -> DubRequest {
        guard voice == copySpeakers else {
            return DubRequest(segments: wanted.map { Line(start: $0.start, end: $0.end, text: $0.text, profile_id: voice) },
                              segment_ids: wanted.indices.map(String.init))
        }
        let srt = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-dub-\(job).srt")
        defer { try? FileManager.default.removeItem(at: srt) }
        try SRT.write(spoken, to: srt)
        let reply = try JSONDecoder().decode(ImportReply.self, from: try await post(
            "dub/import-srt/\(job)", fields: [:], fileField: "file", file: srt, name: "original.srt", type: "application/x-subrip"))
        let originals = reply.segments
        let speaker = originals.compactMap(\.profile_id).first ?? ""

        var used = Set<Int>()
        var lines: [Line] = []
        var ids: [String] = []
        for (i, cue) in wanted.enumerated() {
            func overlap(_ s: ImportReply.Segment) -> Double { min(s.end, cue.end) - max(s.start, cue.start) }
            // The same id makes VoiceStudio use that line's own voice sample; other lines use the best one.
            if let match = originals.max(by: { overlap($0) < overlap($1) }), overlap(match) > 0, used.insert(match.id).inserted {
                ids.append(String(match.id))
            } else {
                ids.append("en\(i)")
            }
            lines.append(Line(start: cue.start, end: cue.end, text: cue.text, profile_id: speaker))
        }
        return DubRequest(segments: lines, segment_ids: ids)
    }

    // MARK: - Server calls

    private struct TaskReply: Decodable { let task_id: String }

    private static func upload(audio: URL, job: String, language: String) async throws -> String {
        let data = try await post("dub/upload",
                                  fields: ["job_id": job, "input_type": "audio", "source_lang": language, "separate_background": "true"],
                                  fileField: "video", file: audio, name: "cascade.m4a", type: "audio/mp4")
        return try JSONDecoder().decode(TaskReply.self, from: data).task_id
    }

    /// Reads a job's progress messages until it finishes; throws if it failed.
    private static func follow(_ task: String, onEvent: @escaping @MainActor ([String: Any]) -> Void) async throws {
        var last = 0
        while true {
            try Task.checkCancellation()
            var parts = URLComponents(url: base.appendingPathComponent("jobs/\(task)/events"), resolvingAgainstBaseURL: false)!
            parts.queryItems = [URLQueryItem(name: "after_seq", value: String(last))]
            let data = try await send(URLRequest(url: parts.url!))
            guard let page = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let job = page["job"] as? [String: Any], let status = job["status"] as? String else {
                throw SubtitleError("Unexpected reply from VoiceStudio.")
            }
            let events = page["events"] as? [[String: Any]] ?? []
            for event in events {
                last = max(last, event["seq"] as? Int ?? last)
                guard let line = event["payload"] as? String, let start = line.firstIndex(of: "{"),
                      let body = try? JSONSerialization.jsonObject(with: Data(line[start...].utf8)) as? [String: Any] else { continue }
                if body["type"] as? String == "error" {
                    throw SubtitleError("VoiceStudio: \(body["error"] as? String ?? body["message"] as? String ?? "the dub failed.")")
                }
                await onEvent(body)
            }
            if !events.isEmpty { continue }   // there may be another page
            switch status {
            case "pending", "running": try await Task.sleep(nanoseconds: 1_000_000_000)
            case "done": return
            default: throw SubtitleError("VoiceStudio: \(job["error"] as? String ?? "the dub was \(status).")")
            }
        }
    }

    /// Stops the job if it's still running and removes Cascade's working copy from VoiceStudio.
    /// Its own task, so it still runs when the dub was cancelled.
    private static func cleanUp(job: String, task: String?) {
        Task.detached {
            if let task {
                var cancel = URLRequest(url: base.appendingPathComponent("tasks/cancel/\(task)"))
                cancel.httpMethod = "POST"
                _ = try? await URLSession.shared.data(for: cancel)
            }
            // A step that was still finishing can save the project again, so check that it's really gone.
            var delete = URLRequest(url: base.appendingPathComponent("dub/history/\(job)"))
            delete.httpMethod = "DELETE"
            for _ in 0..<(task == nil ? 1 : 6) {
                _ = try? await URLSession.shared.data(for: delete)
                if task != nil { try? await Task.sleep(nanoseconds: 4_000_000_000) }
            }
        }
    }

    private static func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response, body: { data })
        return data
    }

    private static func check(_ response: URLResponse, body: () -> Data) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard !(200..<300).contains(status) else { return }
        let json = try? JSONSerialization.jsonObject(with: body()) as? [String: Any]
        let detail = json?["detail"] as? String ?? (json?["detail"] as? [String: Any])?["message"] as? String
        throw SubtitleError("VoiceStudio: \(detail ?? "error HTTP \(status).")")
    }

    /// Sends a form with one file. The form is built on disk, so long audio doesn't fill the memory.
    private static func post(_ path: String, fields: [String: String], fileField: String, file: URL,
                             name: String, type: String) async throws -> Data {
        let boundary = "cascade-\(UUID().uuidString)"
        let form = FileManager.default.temporaryDirectory.appendingPathComponent("\(boundary).form")
        guard FileManager.default.createFile(atPath: form.path, contents: nil) else {
            throw SubtitleError("Couldn't write a temporary file.")
        }
        defer { try? FileManager.default.removeItem(at: form) }
        let output = try FileHandle(forWritingTo: form)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        for (key, value) in fields {
            try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8))
        }
        try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(name)\"\r\nContent-Type: \(type)\r\n\r\n".utf8))
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty { try output.write(contentsOf: chunk) }
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        try output.close()

        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 1800
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "content-type")
        let (data, response) = try await URLSession.shared.upload(for: request, fromFile: form)
        try check(response, body: { data })
        return data
    }
}

/// Copying the voices in a video is off until the user says they have those people's permission.
enum DubConsent {
    @MainActor
    static func ensure() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Copy the voices of the people in your videos?"
        alert.informativeText = """
        VoiceStudio will imitate each speaker's real voice to say the English lines. Only use this \
        for your own voice, or for people who have agreed to have their voice copied.
        """
        alert.addButton(withTitle: "I Have Permission")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Puts a dubbed soundtrack into a video next to the original sound.
enum DubMuxer {
    /// How Cascade recognises its own track, to replace it next time.
    static let trackName = "English (dubbed)"

    /// The video's original sound as .m4a, starting exactly when the video does.
    /// Cascade always keeps the original as the first audio track.
    static func originalAudio(of video: URL, ffmpeg: URL, logURL: URL?) async throws -> URL {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-dub-\(UUID().uuidString).m4a")
        let args = ["-hide_banner", "-nostats", "-loglevel", "warning", "-y", "-i", video.path, "-map", "0:a:0",
                    "-af", "aresample=async=1:first_pts=0", "-ac", "2", "-ar", "48000", "-c:a", "aac", "-b:a", "256k", out.path]
        if case .failure(let error) = await FFmpegJob.run(executable: ffmpeg, arguments: args, logURL: logURL) {
            try? FileManager.default.removeItem(at: out)
            if Task.isCancelled { throw CancellationError() }
            throw SubtitleError("Couldn't read the video's sound (\(error.localizedDescription)).")
        }
        return out
    }

    /// Adds `dub` as the audio track that plays by default; the original stays as the other one.
    /// Video, original sound and subtitles are copied, not re-encoded. Returns the name of a separate
    /// sound file if this format can't hold a second track.
    static func add(_ dub: URL, to video: URL, ffmpeg: URL, logURL: URL?) async throws -> String? {
        let fm = FileManager.default
        let ext = video.pathExtension.lowercased()
        let track = fm.temporaryDirectory.appendingPathComponent("cascade-dub-\(UUID().uuidString).m4a")
        defer { try? fm.removeItem(at: track) }
        func run(_ args: [String]) async throws {
            let result = await FFmpegJob.run(executable: ffmpeg, arguments: ["-hide_banner", "-nostats", "-loglevel", "warning", "-y"] + args, logURL: logURL)
            if Task.isCancelled { throw CancellationError() }
            if case .failure(let error) = result {
                throw SubtitleError("Couldn't add the English sound to the video (\(error.localizedDescription)). The video wasn't changed.")
            }
        }
        try await run(["-i", dub.path, "-c:a", "aac", "-b:a", "192k", track.path])

        guard ["mp4", "m4v", "mov", "mkv"].contains(ext) else {
            let file = video.deletingPathExtension().appendingPathExtension("en-dub.m4a")
            try? fm.removeItem(at: file)
            try fm.copyItem(at: track, to: file)
            return file.lastPathComponent
        }

        let originals = originalTrackCount(video, ffmpeg: ffmpeg)
        let output = video.deletingLastPathComponent().appendingPathComponent(".\(video.lastPathComponent).dub.\(ext)")
        try? fm.removeItem(at: output)
        var args = ["-i", video.path, "-i", track.path, "-map", "0", "-map", "-0:a"]
        for i in 0..<originals { args += ["-map", "0:a:\(i)"] }
        args += ["-map", "1:a:0", "-c", "copy"]
        for i in 0..<originals { args += ["-disposition:a:\(i)", "0"] }
        args += ["-disposition:a:\(originals)", "default",
                 "-metadata:s:a:\(originals)", "language=eng",
                 "-metadata:s:a:\(originals)", "title=\(trackName)",
                 "-metadata:s:a:\(originals)", "handler_name=\(trackName)"]
        if ext != "mkv" { args += ["-movflags", "+faststart"] }
        args.append(output.path)
        do {
            try await run(args)
            let size = (try? fm.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
            guard size > 0 else { throw SubtitleError("Adding the English sound made an empty file, so the video was left unchanged.") }
            _ = try fm.replaceItemAt(video, withItemAt: output)
        } catch {
            try? fm.removeItem(at: output)
            throw error
        }
        return nil
    }

    /// Audio tracks that aren't a dub Cascade added earlier (that one is always last).
    static func originalTrackCount(_ video: URL, ffmpeg: URL) -> Int {
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-hide_banner", "-i", video.path]
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return 1 }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        var total = 0, dubs = 0, inAudio = false
        for line in text.components(separatedBy: "\n") {
            if line.contains("Stream #") {
                inAudio = line.contains(": Audio:")
                if inAudio { total += 1 }
            } else if inAudio, line.contains(": \(trackName)") {
                dubs += 1
                inAudio = false   // count a track once (title and handler name both match)
            }
        }
        return total - dubs
    }
}
#endif
