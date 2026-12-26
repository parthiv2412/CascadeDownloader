import Foundation
import WhisperKit

// Speech recognition with WhisperKit, with language detection and any-language transcription.

enum SpeechModels {
    /// Original Whisper Large v3 (compressed, about 950 MB), used for speech → English translation.
    static let translationModel = "openai_whisper-large-v3_947MB"

    /// Cascade's own model folder: ~/Library/Application Support/Cascade Downloader/models.
    static var storageURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Cascade Downloader/models", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Downloads each speech model once, even if asked for twice at the same time.
actor ModelStore {
    static let shared = ModelStore()
    private var folders: [String: URL] = [:]
    private var inFlight: [String: Task<URL, Error>] = [:]

    func folder(for model: String, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        if let f = folders[model] { return f }
        if let t = inFlight[model] { return try await t.value }
        let task = Task {
            try await WhisperKit.download(
                variant: model,
                downloadBase: SpeechModels.storageURL,
                progressCallback: { p in progress(p.fractionCompleted) }
            )
        }
        inFlight[model] = task
        defer { inFlight[model] = nil }
        let url = try await task.value
        folders[model] = url
        return url
    }
}

/// Runs Whisper on-device via WhisperKit (Core ML → Apple GPU + Neural Engine).
final class Transcriber: @unchecked Sendable {
    private var pipe: WhisperKit?
    private var loadedModel: String?
    private var cancelRequested = false

    func cancel() { cancelRequested = true }

    /// Fraction of the current transcription completed (0...1).
    var fraction: Double { pipe?.progress.fractionCompleted ?? 0 }

    func load(model: String, onDownloadProgress: @escaping @Sendable (Double) -> Void) async throws {
        if loadedModel == model, pipe != nil { return }
        pipe = nil
        let folder = try await ModelStore.shared.folder(for: model, progress: onDownloadProgress)
        let config = WhisperKitConfig(
            model: model,
            downloadBase: SpeechModels.storageURL,
            modelFolder: folder.path,
            verbose: false,
            prewarm: true,
            load: true,
            download: false
        )
        pipe = try await WhisperKit(config)
        loadedModel = model
    }

    /// Detects the spoken language by checking up to three 30-second windows where the audio
    /// is loudest (so silence or an intro jingle doesn't decide it) and taking a majority vote.
    func detectLanguage(_ samples: [Float]) async throws -> String {
        guard let pipe else { throw SubtitleError("Speech model isn't loaded.") }
        let window = 16_000 * 30
        guard samples.count > window else {
            return try await pipe.detectLangauge(audioArray: samples).language
        }

        // Score each 30 s window by RMS energy; pick the three loudest that don't overlap.
        var scored: [(start: Int, rms: Float)] = []
        var start = 0
        while start + window <= samples.count {
            var sum: Float = 0
            var i = start
            while i < start + window { sum += samples[i] * samples[i]; i += 8 }
            scored.append((start, (sum / Float(window / 8)).squareRoot()))
            start += window
        }
        let picks = scored.sorted { $0.rms > $1.rms }.prefix(3)

        var votes: [String: Int] = [:]
        var confidence: [String: Float] = [:]
        for pick in picks {
            try Task.checkCancellation()
            let slice = Array(samples[pick.start..<(pick.start + window)])
            let result = try await pipe.detectLangauge(audioArray: slice)
            votes[result.language, default: 0] += 1
            confidence[result.language, default: 0] += result.langProbs[result.language] ?? 0
        }
        let best = votes.max { a, b in
            a.value != b.value ? a.value < b.value : (confidence[a.key] ?? 0) < (confidence[b.key] ?? 0)
        }
        guard let language = best?.key, !language.isEmpty else {
            throw SubtitleError("Couldn't tell which language is spoken.")
        }
        return language
    }

    /// Style example for English verbatim mode. Whisper copies the style of its prompt, so showing it
    /// uncensored words, fillers and sounds stops it writing "f***", "[ __ ]" or tidying speech up.
    /// (Whisper learned the masking from censored captions in its training data; it has no filter.)
    static let verbatimStylePrompt =
        "Uh, um, yeah. Oh my God. Fuck, shit, damn. Mm, ah, ah. Like, you know, I- I mean, fuckin' hell."

    /// Japanese version: moans, breaths, fillers and explicit words written out plainly, so Whisper keeps
    /// them instead of tidying the speech or writing masked forms like "ち〇ぽ" learned from censored captions.
    static let verbatimStylePromptJapanese =
        "あっ、あっ…んっ、はぁ、はぁ。えっと、うん。気持ちいい、もっと。やばい、イクっ、イっちゃう。ちんぽ、おまんこ、おっぱい、エッチしよ。"

    /// Builds the decoder prompt: the user's own words (names, slang, spellings) plus, for English in
    /// verbatim mode, the uncensored style example. Kept short so it never crowds out the audio.
    func promptTokens(userPrompt: String, language: String, verbatim: Bool) -> [Int]? {
        guard let tokenizer = pipe?.tokenizer else { return nil }
        var parts: [String] = []
        if verbatim, language == "en" { parts.append(Self.verbatimStylePrompt) }
        if verbatim, language == "ja" { parts.append(Self.verbatimStylePromptJapanese) }
        let user = userPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !user.isEmpty { parts.append(user) }
        guard !parts.isEmpty else { return nil }
        let tokens = tokenizer.encode(text: " " + parts.joined(separator: " "))
            .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        // Whisper allows about 224 prompt tokens; keep the most recent part, like OpenAI's reference code.
        return tokens.isEmpty ? nil : Array(tokens.suffix(200))
    }

    /// - Parameter task: `.transcribe` keeps the spoken language; `.translate` makes Whisper write
    ///   English directly from the audio (offline translation, no filter).
    func transcribe(_ samples: [Float], language: String, prompt: String = "", verbatim: Bool = true,
                    task: DecodingTask = .transcribe) async throws -> [RawSegment] {
        guard let pipe else { throw SubtitleError("Speech model isn't loaded.") }
        cancelRequested = false

        var opts = DecodingOptions()
        opts.task = task
        opts.language = language
        opts.detectLanguage = false
        opts.usePrefillPrompt = true
        // Full temperature ladder 0, 0.2 … 1.0 (OpenAI's reference and Buzz): when a window decodes
        // badly it is retried hotter instead of being dropped.
        opts.temperature = 0
        opts.temperatureIncrementOnFallback = 0.2
        opts.temperatureFallbackCount = 5
        opts.skipSpecialTokens = true
        opts.withoutTimestamps = false
        opts.wordTimestamps = false
        // No word is ever suppressed: only the blank-at-start guard stays on.
        opts.suppressTokens = []
        opts.suppressBlank = true
        // The prompt is in the output language, so English for translation.
        opts.promptTokens = promptTokens(userPrompt: prompt, language: task == .translate ? "en" : language,
                                         verbatim: verbatim)
        // Whisper's standard guards against looping / low-confidence / silent windows.
        opts.compressionRatioThreshold = 2.4
        opts.logProbThreshold = -1.0
        // Verbatim mode keeps whispered and breathy speech, which Whisper often rates as "no speech".
        opts.noSpeechThreshold = verbatim ? 0.8 : 0.6
        // Voice-activity-based chunking: splits long audio at silences instead of fixed 30 s windows.
        opts.chunkingStrategy = .vad

        let results = try await pipe.transcribe(
            audioArray: samples,
            decodeOptions: opts,
            callback: { [weak self] _ in (self?.cancelRequested ?? false) ? false : nil }
        )
        if cancelRequested { throw CancellationError() }

        let segments: [TranscriptionSegment] = results.flatMap { $0.segments }
        return segments.map { (s: TranscriptionSegment) -> RawSegment in
            RawSegment(
                start: Double(s.start),
                end: Double(s.end),
                text: s.text,
                avgLogprob: Double(s.avgLogprob),
                noSpeechProb: Double(s.noSpeechProb),
                compressionRatio: Double(s.compressionRatio)
            )
        }
    }
}
