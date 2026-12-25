import Foundation

/// Creates subtitles for finished videos, one video at a time (the speech model is large):
///
/// 1. Extract the audio (16 kHz mono) — AVFoundation
/// 2. Load Whisper (downloaded once into Cascade's own folder)
/// 3. Detect the spoken language
/// 4. Transcribe on the Mac, clean up, save `video.<lang>.srt` and `video.<lang>.txt`
/// 5. Translate to English with Claude / GPT / Gemini, save `video.en.srt`
/// 6. Merge both as soft subtitle tracks into the video (English on by default)
///
/// "English only" jobs skip 1–4: they translate the `video.<lang>.srt` already next to the video.
final class SubtitleService {
    private weak var manager: DownloadManager?
    private let transcriber = Transcriber()
    private var waiting: [UUID] = []
    /// What a queued job does (anything not listed is a full subtitle job).
    enum Job { case full, englishOnly, mergeOnly, dub }
    private var jobs: [UUID: Job] = [:]
    private var current: (id: UUID, task: Task<Void, Never>)?

    init(manager: DownloadManager) {
        self.manager = manager
    }

    static let videoExtensions = ["mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "flv", "wmv"]

    static func canTranscribe(_ record: DownloadRecord) -> Bool {
        record.status == .completed && videoExtensions.contains(record.fileURL.pathExtension.lowercased())
    }

    func isQueuedOrRunning(_ id: UUID) -> Bool {
        current?.id == id || waiting.contains(id)
    }

    /// The non-English subtitles already next to the video (e.g. `video.ja.srt`) and their language code.
    static func sourceSubtitles(for record: DownloadRecord) -> (url: URL, language: String)? {
        let video = record.fileURL
        let base = video.deletingPathExtension()
        let folder = video.deletingLastPathComponent()
        let fm = FileManager.default
        if let language = record.subtitleLanguage, language != "en" {
            let url = base.appendingPathExtension("\(language).srt")
            if fm.fileExists(atPath: url.path) { return (url, language) }
        }
        // Otherwise look for video.<code>.srt on disk (made earlier, or by another tool).
        let prefix = base.lastPathComponent + "."
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        for name in names.sorted() where name.hasPrefix(prefix) && name.lowercased().hasSuffix(".srt") {
            let code = String(name.dropFirst(prefix.count).dropLast(4)).lowercased()
            guard code != "en", (2...3).contains(code.count), code.allSatisfy(\.isLetter) else { continue }
            return (folder.appendingPathComponent(name), code)
        }
        return nil
    }

    /// The .srt files next to the video as tracks: English first (on by default), then the original language.
    /// - Parameters:
    ///   - language: the original language when the job knows it (an English video then gets only its
    ///     English track); otherwise it's found from the saved language or the files on disk.
    ///   - includeEnglish: false when this job couldn't make English, so an older `video.en.srt` isn't used.
    static func subtitleTracks(for record: DownloadRecord, language: String? = nil,
                               includeEnglish: Bool = true) -> [(url: URL, language: String, title: String)] {
        var tracks: [(url: URL, language: String, title: String)] = []
        let base = record.fileURL.deletingPathExtension()
        let fm = FileManager.default
        let english = base.appendingPathExtension("en.srt")
        if includeEnglish, fm.fileExists(atPath: english.path) { tracks.append((english, "en", "English")) }
        if let language {
            let original = base.appendingPathExtension("\(language).srt")
            if language != "en", fm.fileExists(atPath: original.path) {
                tracks.append((original, language, Languages.name(language)))
            }
        } else if let source = sourceSubtitles(for: record) {
            tracks.append((source.url, source.language, Languages.name(source.language)))
        }
        return tracks
    }

    /// The one merge step every job ends with: puts `tracks` into the video, replacing all of its old
    /// subtitle tracks (video and audio are copied, not re-encoded). Returns a note if the format can't hold them.
    @MainActor
    private func mergeIntoVideo(_ item: DownloadItem, tracks: [(url: URL, language: String, title: String)]) async throws -> String? {
        guard !tracks.isEmpty, let manager else { return nil }
        guard let ffmpeg = FFmpegLocator.find(override: manager.settings.ffmpegPathOverride) else {
            throw DownloadError.ffmpegMissing
        }
        item.subtitleStage = "Merging subtitles into the video"
        item.subtitleProgress = nil
        return try await SubtitleMuxer.embed(tracks, into: item.record.fileURL, ffmpeg: ffmpeg,
                                             logURL: DownloadManager.ffmpegLogURL(for: item.id))
    }

    /// `.englishOnly`: translate the existing subtitles to English without transcribing again.
    /// `.mergeOnly`: put the .srt files next to the video into it, replacing its old subtitle tracks.
    /// `.dub`: add an English soundtrack made by VoiceStudio (creates any missing subtitles first).
    func enqueue(_ item: DownloadItem, job: Job = .full) {
        guard Self.canTranscribe(item.record), !isQueuedOrRunning(item.id) else { return }
        switch job {
        case .full, .dub: break
        case .englishOnly: guard Self.sourceSubtitles(for: item.record) != nil else { return }
        case .mergeOnly: guard !Self.subtitleTracks(for: item.record).isEmpty else { return }
        }
        jobs[item.id] = job
        waiting.append(item.id)
        switch job {
        case .full: item.subtitleStage = "Waiting for subtitles"
        case .englishOnly: item.subtitleStage = "Waiting for English subtitles"
        case .mergeOnly: item.subtitleStage = "Waiting to merge subtitles"
        case .dub: item.subtitleStage = "Waiting for English dub"
        }
        item.subtitleProgress = nil
        startNext()
    }

    func cancel(_ item: DownloadItem) {
        if current?.id == item.id {
            transcriber.cancel()
            current?.task.cancel()
        } else {
            waiting.removeAll { $0 == item.id }
            jobs[item.id] = nil
            item.subtitleStage = nil
            item.subtitleProgress = nil
        }
    }

    private func startNext() {
        guard current == nil, let manager else { return }
        while let id = waiting.first {
            waiting.removeFirst()
            let job = jobs.removeValue(forKey: id) ?? .full
            guard let item = manager.items.first(where: { $0.id == id }) else { continue }
            let task = Task { @MainActor [weak self] in
                await self?.run(item, job: job)
                self?.current = nil
                self?.startNext()
            }
            current = (id, task)
            return
        }
    }

    // MARK: - The job

    @MainActor
    private func run(_ item: DownloadItem, job: Job = .full) async {
        guard let manager else { return }
        let settings = manager.settings
        let video = item.record.fileURL
        let base = video.deletingPathExtension()
        // Keep the Mac awake until the job is done (transcription can take a while).
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Creating subtitles")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        switch job {
        case .full: break
        case .englishOnly: await runEnglishOnly(item); return
        case .mergeOnly: await runMergeOnly(item); return
        case .dub:
            #if !APPSTORE
            await runDub(item)
            #endif
            return
        }

        func stage(_ text: String, _ progress: Double? = nil) {
            item.subtitleStage = text
            item.subtitleProgress = progress
        }

        do {
            // Check for ffmpeg up front so a long transcription doesn't fail at the merge step.
            guard FFmpegLocator.find(override: settings.ffmpegPathOverride) != nil else {
                throw DownloadError.ffmpegMissing
            }

            // 1. Audio
            stage("Extracting audio", 0)
            let (samples, duration) = try await AudioExtractor.extract(url: video) { p in
                Task { @MainActor in if item.subtitleStage == "Extracting audio" { item.subtitleProgress = p } }
            }

            // 2. Speech model
            stage("Loading speech model")
            try await transcriber.load(model: settings.whisperModel.rawValue) { p in
                Task { @MainActor in
                    if p < 1 { item.subtitleStage = "Downloading speech model (one time)"; item.subtitleProgress = p }
                }
            }

            // 3. Language
            try Task.checkCancellation()
            stage("Detecting language")
            let language = try await transcriber.detectLanguage(samples)
            let languageName = Languages.name(language)

            // 4. Transcribe + clean
            stage("Transcribing \(languageName)", 0)
            let speech = transcriber
            let poller = Task { @MainActor in
                while !Task.isCancelled {
                    item.subtitleProgress = speech.fraction
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            let raw: [RawSegment]
            do {
                raw = try await transcriber.transcribe(samples, language: language,
                                                     prompt: settings.speechPrompt,
                                                     verbatim: settings.verbatimTranscripts)
                poller.cancel()
            } catch {
                poller.cancel()
                throw error
            }
            stage("Cleaning up subtitles")
            let (cues, _) = SubtitleCleaner.clean(raw, audioDuration: duration, language: language,
                                                  verbatim: settings.verbatimTranscripts)
            guard !cues.isEmpty else { throw SubtitleError("No speech was recognised in this video.") }

            let originalSRT = base.appendingPathExtension("\(language).srt")
            try SRT.write(cues, to: originalSRT)
            var files = [originalSRT.lastPathComponent]
            // Plain-text transcript too (like Buzz's TXT export), one line per subtitle.
            let transcript = base.appendingPathExtension("\(language).txt")
            try cues.map(\.text).joined(separator: "\n").appending("\n")
                .write(to: transcript, atomically: true, encoding: .utf8)
            files.append(transcript.lastPathComponent)
            var warning: String?

            // 5. English
            var englishSRT: URL?
            if language == "en" {
                englishSRT = originalSRT
            } else if settings.translateToEnglish {
                let english = try await makeEnglish(cues, language: language, base: base, settings: settings,
                                                    item: item, audio: { (samples, duration) }, stage: stage)
                englishSRT = english.url
                warning = english.warning
                if let url = english.url { files.append(url.lastPathComponent) }
            }

            // 6. Merge into the video
            if settings.embedSubtitles {
                let tracks = Self.subtitleTracks(for: item.record, language: language,
                                                 includeEnglish: englishSRT != nil)
                if let note = try await mergeIntoVideo(item, tracks: tracks) {
                    warning = [warning, note].compactMap { $0 }.joined(separator: " ")
                }
            }

            item.record.subtitleLanguage = language
            item.record.subtitleFiles = files
            item.record.errorMessage = warning
            item.subtitleStage = nil
            item.subtitleProgress = nil
            Notifier.notify(title: "Subtitles ready",
                            body: "\(item.record.fileName) — \(languageName)\(englishSRT != nil && language != "en" ? " + English" : "")",
                            fileURL: video)
        } catch is CancellationError {
            item.subtitleStage = nil
            item.subtitleProgress = nil
        } catch {
            item.subtitleStage = nil
            item.subtitleProgress = nil
            item.record.errorMessage = "Subtitles: \(error.localizedDescription)"
        }
        manager.markDirty()
    }

    /// Step 5: writes `video.en.srt` and returns it, or a note saying why there's no English.
    /// Whisper translates from the audio; the other choices translate the subtitle lines.
    @MainActor
    private func makeEnglish(_ cues: [Cue], language: String, base: URL, settings: AppSettings, item: DownloadItem,
                             audio: () async throws -> (samples: [Float], duration: Double),
                             stage: (String, Double?) -> Void) async throws -> (url: URL?, warning: String?) {
        let provider = settings.translationProvider
        let key = provider.isLocal ? "" : APIKeys.key(for: provider)
        let url = base.appendingPathExtension("en.srt")
        if provider == .whisper {
            // Offline: Whisper writes English straight from the audio. The Large v3 Turbo models
            // (both of Cascade's large choices) weren't trained to translate, so this pass uses
            // the original Large v3, compressed.
            let (samples, duration) = try await audio()
            stage("Loading translation model", nil)
            try await transcriber.load(model: SpeechModels.translationModel) { p in
                Task { @MainActor in
                    if p < 1 { item.subtitleStage = "Downloading translation model (one time)"; item.subtitleProgress = p }
                }
            }
            stage("Translating to English on this Mac", 0)
            let speech = transcriber
            let poller = Task { @MainActor in
                while !Task.isCancelled {
                    item.subtitleProgress = speech.fraction
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            defer { poller.cancel() }
            let rawEnglish = try await transcriber.transcribe(samples, language: language,
                                                              prompt: settings.speechPrompt,
                                                              verbatim: settings.verbatimTranscripts,
                                                              task: .translate)
            let (english, _) = SubtitleCleaner.clean(rawEnglish, audioDuration: duration, language: "en",
                                                     verbatim: settings.verbatimTranscripts)
            guard !english.isEmpty else { return (nil, "Whisper couldn't make an English translation of this video.") }
            try SRT.write(english, to: url)
            return (url, nil)
        }
        guard let key else {
            return (nil, "No \(provider.displayName) API key, so the English translation was skipped (Settings → Subtitles).")
        }
        guard AIConsent.ensure(provider) else {
            return (nil, "You didn't allow sending subtitle text to \(provider.displayName), so the English translation was skipped.")
        }
        stage(provider == .ollama ? "Translating to English on this Mac" : "Translating to English", 0)
        let translator = SubtitleTranslator(provider: provider, apiKey: key,
                                            model: settings.translationModel(for: provider),
                                            sourceLanguage: language,
                                            verbatim: settings.verbatimTranscripts)
        let english = try await translator.translate(
            cues.map(\.text),
            progress: { p in Task { @MainActor in item.subtitleProgress = p } },
            log: { line in NSLog("Cascade subtitles: \(line)") }
        )
        try SRT.write(zip(cues, english).map { Cue(start: $0.start, end: $0.end, text: $1) }, to: url)
        return (url, nil)
    }

    /// Merges the .srt files next to the video into it (even with the "merge" setting off),
    /// replacing every subtitle track it already has. Video and audio are copied, not re-encoded.
    @MainActor
    private func runMergeOnly(_ item: DownloadItem) async {
        guard let manager else { return }
        let video = item.record.fileURL
        do {
            let tracks = Self.subtitleTracks(for: item.record)
            guard !tracks.isEmpty else { throw SubtitleError("No .srt files were found next to the video.") }
            let note = try await mergeIntoVideo(item, tracks: tracks)
            var files = item.record.subtitleFiles ?? []
            for track in tracks where !files.contains(track.url.lastPathComponent) {
                files.append(track.url.lastPathComponent)
            }
            item.record.subtitleFiles = files
            if item.record.subtitleLanguage == nil {
                item.record.subtitleLanguage = tracks.first { $0.language != "en" }?.language ?? "en"
            }
            item.record.errorMessage = note
            if note == nil {
                Notifier.notify(title: "Subtitles merged",
                                body: "\(item.record.fileName) — \(tracks.map(\.title).joined(separator: " + "))",
                                fileURL: video)
            }
        } catch is CancellationError {
        } catch {
            item.record.errorMessage = "Merge subtitles: \(error.localizedDescription)"
        }
        item.subtitleStage = nil
        item.subtitleProgress = nil
        manager.markDirty()
    }

    #if !APPSTORE
    /// Adds an English soundtrack: the English subtitles spoken by VoiceStudio over the original
    /// background sound. Creates the original and English subtitles first if they aren't there yet.
    @MainActor
    private func runDub(_ item: DownloadItem) async {
        guard let manager else { return }
        let settings = manager.settings
        let video = item.record.fileURL
        let english = video.deletingPathExtension().appendingPathExtension("en.srt")
        let log = DownloadManager.ffmpegLogURL(for: item.id).deletingPathExtension().appendingPathExtension("dub.log")
        var temporary: [URL] = []
        defer {
            temporary.forEach { try? FileManager.default.removeItem(at: $0) }
            item.subtitleStage = nil
            item.subtitleProgress = nil
            manager.markDirty()
        }

        do {
            guard let ffmpeg = FFmpegLocator.find(override: settings.ffmpegPathOverride) else { throw DownloadError.ffmpegMissing }
            // Check for VoiceStudio before spending time on subtitles.
            item.subtitleStage = "Starting VoiceStudio"
            try await VoiceStudio.start()

            if Self.sourceSubtitles(for: item.record) == nil {
                await run(item, job: .full)
                try Task.checkCancellation()
                if item.record.subtitleLanguage == "en" { throw SubtitleError("This video is already in English.") }
            }
            guard let source = Self.sourceSubtitles(for: item.record) else {
                throw SubtitleError(item.record.errorMessage ?? "The subtitles couldn't be made.")
            }
            if !FileManager.default.fileExists(atPath: english.path) {
                await runEnglishOnly(item)
                try Task.checkCancellation()
                guard FileManager.default.fileExists(atPath: english.path) else {
                    throw SubtitleError(item.record.errorMessage ?? "The English subtitles couldn't be made.")
                }
            }
            let spoken = SRT.parse(try String(contentsOf: source.url, encoding: .utf8))
            let wanted = SRT.parse(try String(contentsOf: english, encoding: .utf8))

            item.subtitleStage = "Reading the video's sound"
            item.subtitleProgress = nil
            let audio = try await DubMuxer.originalAudio(of: video, ffmpeg: ffmpeg, logURL: log)
            temporary.append(audio)
            let dub = try await VoiceStudio.dub(audio: audio, source: spoken, language: source.language, english: wanted,
                                                voice: settings.dubVoice) { text, progress in
                item.subtitleStage = text
                item.subtitleProgress = progress
            }
            temporary.append(dub)

            item.subtitleStage = "Adding the English sound to the video"
            item.subtitleProgress = nil
            let separate = try await DubMuxer.add(dub, to: video, ffmpeg: ffmpeg, logURL: log)
            if let separate, !(item.record.subtitleFiles ?? []).contains(separate) {
                item.record.subtitleFiles = (item.record.subtitleFiles ?? []) + [separate]
            }
            item.record.dubbed = true
            item.record.errorMessage = separate.map { "This video format can't hold a second sound track, so the English sound was saved as \($0)." }
            Notifier.notify(title: "English dub ready", body: item.record.fileName, fileURL: video)
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { item.record.errorMessage = "English dub: \(error.localizedDescription)" }
        }
    }
    #endif

    /// Makes only `video.en.srt` from the subtitles already next to the video (e.g. `video.ja.srt`),
    /// keeping their timings, then merges both tracks into the video. No transcription.
    @MainActor
    private func runEnglishOnly(_ item: DownloadItem) async {
        guard let manager else { return }
        let settings = manager.settings
        let video = item.record.fileURL
        let base = video.deletingPathExtension()

        func stage(_ text: String, _ progress: Double? = nil) {
            item.subtitleStage = text
            item.subtitleProgress = progress
        }

        do {
            guard let source = Self.sourceSubtitles(for: item.record) else {
                throw SubtitleError("No subtitle file to translate was found next to the video. Create subtitles first.")
            }
            stage("Reading \(source.url.lastPathComponent)")
            let cues = SRT.parse(try String(contentsOf: source.url, encoding: .utf8))
            guard !cues.isEmpty else { throw SubtitleError("\(source.url.lastPathComponent) has no subtitles in it.") }
            let language = source.language
            let languageName = Languages.name(language)

            let english = try await makeEnglish(cues, language: language, base: base, settings: settings, item: item,
                                                audio: {
                                                    stage("Extracting audio", 0)
                                                    return try await AudioExtractor.extract(url: video) { p in
                                                        Task { @MainActor in
                                                            if item.subtitleStage == "Extracting audio" { item.subtitleProgress = p }
                                                        }
                                                    }
                                                }, stage: stage)
            var warning = english.warning
            if let englishSRT = english.url {
                if settings.embedSubtitles {
                    let note = try await mergeIntoVideo(item, tracks: Self.subtitleTracks(for: item.record, language: language))
                    warning = [warning, note].compactMap { $0 }.joined(separator: " ")
                }
                var files = item.record.subtitleFiles ?? [source.url.lastPathComponent]
                if !files.contains(englishSRT.lastPathComponent) { files.append(englishSRT.lastPathComponent) }
                item.record.subtitleFiles = files
                item.record.subtitleLanguage = language
                Notifier.notify(title: "English subtitles ready",
                                body: "\(item.record.fileName) — from \(languageName)", fileURL: video)
            }
            item.record.errorMessage = warning
            item.subtitleStage = nil
            item.subtitleProgress = nil
        } catch is CancellationError {
            item.subtitleStage = nil
            item.subtitleProgress = nil
        } catch {
            item.subtitleStage = nil
            item.subtitleProgress = nil
            item.record.errorMessage = "English subtitles: \(error.localizedDescription)"
        }
        manager.markDirty()
    }
}

/// Adds subtitle tracks to a finished video without re-encoding.
enum SubtitleMuxer {
    /// Replaces any subtitle tracks in `video` with `tracks` (first one on by default).
    /// Keeps every video/audio stream, the cover art and the metadata.
    /// Returns a note if the container can't hold subtitles (the .srt files are still there).
    static func embed(_ tracks: [(url: URL, language: String, title: String)], into video: URL,
                      ffmpeg: URL, logURL: URL?) async throws -> String? {
        guard !tracks.isEmpty else { return nil }
        let ext = video.pathExtension.lowercased()
        let codec: String
        let format: String
        switch ext {
        case "mp4", "m4v", "mov": codec = "mov_text"; format = ext == "mov" ? "mov" : "mp4"
        case "mkv": codec = "srt"; format = "matroska"
        default: return "This video format can't hold subtitle tracks; use the .srt files next to it."
        }

        let output = video.deletingLastPathComponent().appendingPathComponent(".\(video.lastPathComponent).subs.\(ext)")
        try? FileManager.default.removeItem(at: output)

        var args = ["-hide_banner", "-nostats", "-loglevel", "warning", "-y", "-i", video.path]
        for track in tracks { args += ["-i", track.url.path] }
        args += ["-map", "0", "-map", "-0:s"]
        for i in tracks.indices { args += ["-map", "\(i + 1):0"] }
        args += ["-c", "copy", "-c:s", codec]
        for (i, track) in tracks.enumerated() {
            args += ["-metadata:s:s:\(i)", "language=\(Languages.iso6392(track.language))",
                     "-metadata:s:s:\(i)", "title=\(track.title)",
                     "-disposition:s:\(i)", i == 0 ? "default" : "0"]
        }
        if format != "matroska" { args += ["-movflags", "+faststart"] }
        args += ["-f", format, output.path]

        let tagLog = logURL?.deletingPathExtension().appendingPathExtension("subtitles.log")
        switch await FFmpegJob.run(executable: ffmpeg, arguments: args, logURL: tagLog) {
        case .success:
            // Only replace the video with a real file; a missing or empty output keeps the original.
            let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
            guard size > 0 else {
                try? FileManager.default.removeItem(at: output)
                throw SubtitleError("Merging made an empty file, so the video was left unchanged. The .srt files are saved next to it.")
            }
            _ = try FileManager.default.replaceItemAt(video, withItemAt: output)
            return nil
        case .failure(let error):
            try? FileManager.default.removeItem(at: output)
            throw SubtitleError("Couldn't merge the subtitles into the video (\(error.localizedDescription)). The .srt files are saved next to it.")
        }
    }
}
