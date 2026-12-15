import Foundation

/// Cleans raw Whisper output: drops hallucinated lines (silence/music "ghost" text), collapses
/// repetition loops, merges duplicates, splits long lines and repairs subtitle timing.
enum SubtitleCleaner {
    /// Phrases Whisper commonly invents over silence or music (learned from YouTube captions).
    private static let hallucinationPhrases = [
        "ご視聴ありがとうございま", "ご視聴いただき", "ご覧いただきありがとう",
        "チャンネル登録", "高評価", "字幕", "提供", "お送りしました",
        "Thank you for watching", "thank you for watching", "Thanks for watching", "Subtitles by",
        "Please subscribe", "please subscribe", "Amara.org", "字幕由", "请不吝点赞", "订阅",
        "시청해 주셔서 감사합니다", "Sous-titres", "Untertitel", "Subtítulos",
    ]

    struct Stats {
        var input = 0, lowConfidence = 0, hallucination = 0, empty = 0, duplicate = 0, output = 0
        var summary: String {
            "\(input) raw segments → \(output) subtitles (removed: \(lowConfidence) low-confidence, \(hallucination) known hallucinations, \(duplicate) repeats, \(empty) empty)"
        }
    }

    /// - Parameter verbatim: keep the speech word for word: unmask censored words ("f***" → "fuck"),
    ///   keep repeated sounds and words, and only drop lines Whisper is very sure aren't speech.
    static func clean(_ raw: [RawSegment], audioDuration: Double, language: String,
                      verbatim: Bool = true) -> (cues: [Cue], stats: Stats) {
        let cjk = Languages.isCJK(language)
        var stats = Stats()
        stats.input = raw.count
        var kept: [Cue] = []

        for seg in raw.sorted(by: { $0.start < $1.start }) {
            var text = normalize(seg.text)
            text = verbatim ? collapseLoops(text) : collapseRepeats(text)
            if verbatim, language == "en" { text = unmask(text) }
            if verbatim, language == "ja" { text = unmaskJapanese(text) }

            guard text.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }) else {
                stats.empty += 1; continue
            }
            // Low-confidence: Whisper itself thought this was probably not speech, or decoded it very poorly.
            // Verbatim mode is looser so quiet, breathy or slurred lines survive.
            let lowConfidence = verbatim
                ? (seg.noSpeechProb > 0.85 && seg.avgLogprob < -1.0) || seg.avgLogprob < -2.0 || seg.compressionRatio > 3.0
                : (seg.noSpeechProb > 0.6 && seg.avgLogprob < -0.8) || seg.avgLogprob < -1.5 || seg.compressionRatio > 2.8
            if lowConfidence {
                stats.lowConfidence += 1; continue
            }
            if text.count < 60, hallucinationPhrases.contains(where: { text.contains($0) }) {
                stats.hallucination += 1; continue
            }
            // Same line repeated back-to-back is a decoding loop: merge into the previous cue.
            if let last = kept.last, last.text == text, seg.start - last.end < 5 {
                kept[kept.count - 1].end = max(last.end, seg.end)
                stats.duplicate += 1; continue
            }
            kept.append(Cue(start: max(0, seg.start), end: min(seg.end, audioDuration), text: text))
        }

        kept = kept.flatMap { splitLong($0, maxChars: cjk ? 42 : 84) }
        repairTiming(&kept, audioDuration: audioDuration, secondsPerChar: cjk ? 0.25 : 0.07)
        stats.output = kept.count
        return (kept, stats)
    }

    /// Removes Whisper control tokens and tidies whitespace.
    static func normalize(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "[\\r\\n]+", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "あああああああ" → "あああ", "そうそうそうそうそう" → "そうそう", "no no no no no" → "no no ".
    static func collapseRepeats(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "(.)\\1{4,}", with: "$1$1$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "(.{2,15}?)\\1{2,}", with: "$1$1", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Verbatim version of `collapseRepeats`: real speech repeats ("oh oh oh", "yes yes yes yes"), so
    /// only runaway decoding loops (a sound 10+ times, a word or phrase 6+ times) are shortened.
    static func collapseLoops(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "(.)\\1{9,}", with: "$1$1$1$1$1$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "(.{2,15}?)\\1{5,}", with: "$1$1$1$1", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Whisper sometimes writes swear words masked, the way the captions it learned from did.
    /// Restores the unambiguous English ones; anything it can't be sure of is left as written.
    private static let maskedWords: [(pattern: String, word: String)] = {
        let end = "(?![a-z*#@_'])"   // "\\b" doesn't work after a "*"
        return [
            ("\\bmother ?f[*#@_]+(?:c?k)?(er|ers|ing|in')?" + end, "motherfuck"),
            ("\\bf[*#@_]{2,}(?:c?k)?(ing|in'|ed|er|ers|s)?" + end, "fuck"),
            ("\\bf(?:u[*#@_]+|[*#@_]+u?)c?k(ing|in'|ed|er|ers|s)?" + end, "fuck"),
            ("\\bsh[*#@_]+t(ty|s)?" + end, "shit"),
            ("\\bs(?:[*#@_]{2}t|[*#@_]{3})(ty|s)?" + end, "shit"),
            ("\\bb(?:[*#@_]+(?:t?ch|h)|[*#@_]{4})(es|y)?" + end, "bitch"),
            ("\\ba[*#@_]{2}hole(s)?" + end, "asshole"),
            ("\\bc[*#@_]{2}t(s)?" + end, "cunt"),
            ("\\bd[*#@_]+mn(ed|it)?" + end, "damn"),
        ]
    }()

    static func unmask(_ s: String) -> String {
        guard s.contains(where: { "*#@_".contains($0) }) else { return s }
        var t = s
        for (pattern, word) in maskedWords {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            for m in re.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
                guard let whole = Range(m.range, in: t) else { continue }
                let suffix = Range(m.range(at: 1), in: t).map { String(t[$0]) } ?? ""
                var replacement = word + suffix
                if t[whole].first?.isUppercase == true { replacement = replacement.prefix(1).uppercased() + replacement.dropFirst() }
                let letters = t[whole].filter(\.isLetter)
                if letters.count > 1, letters.allSatisfy(\.isUppercase) { replacement = replacement.uppercased() }
                t.replaceSubrange(whole, with: replacement)
            }
        }
        return t
    }

    /// Japanese masked words ("ち〇ぽ", "おま○こ", "セ×クス"): restores the unambiguous ones.
    private static let maskedJapanese: [(pattern: String, word: String)] = {
        let m = "[〇○●◯◎＊*×✕□■]"
        return [
            ("お\(m)んこ|おま\(m)こ|お\(m){2}こ", "おまんこ"),
            ("オ\(m)ンコ|オマ\(m)コ|オ\(m){2}コ", "オマンコ"),
            ("ま\(m)こ", "まんこ"), ("マ\(m)コ", "マンコ"),
            ("ち\(m)ぽ", "ちんぽ"), ("チ\(m)ポ", "チンポ"),
            ("ち\(m)こ", "ちんこ"), ("チ\(m)コ", "チンコ"),
            ("ち\(m)ちん", "ちんちん"), ("チ\(m)チン", "チンチン"),
            ("セ\(m)クス|セッ\(m)ス", "セックス"),
            ("ク\(m)ニ", "クンニ"), ("フェ\(m)", "フェラ"),
        ]
    }()

    static func unmaskJapanese(_ s: String) -> String {
        guard s.contains(where: { "〇○●◯◎＊*×✕□■".contains($0) }) else { return s }
        var t = s
        for (pattern, word) in maskedJapanese {
            t = t.replacingOccurrences(of: pattern, with: word, options: .regularExpression)
        }
        return t
    }

    /// Splits very long lines at punctuation (or spaces) so subtitles stay readable.
    private static func splitLong(_ cue: Cue, maxChars: Int) -> [Cue] {
        let chars = Array(cue.text)
        guard chars.count > maxChars, chars.count > 16 else { return [cue] }
        let strong: Set<Character> = ["。", "、", "？", "！", "?", "!", ".", ",", ";", "，", "；"]
        let mid = chars.count / 2
        func nearest(_ set: (Character) -> Bool) -> Int? {
            var best: Int?
            for i in 8..<(chars.count - 8) where set(chars[i]) {
                if best == nil || abs(i - mid) < abs(best! - mid) { best = i }
            }
            return best
        }
        guard let cut = nearest({ strong.contains($0) }) ?? nearest({ $0 == " " }) else { return [cue] }
        let left = String(chars[...cut]).trimmingCharacters(in: .whitespaces)
        let right = String(chars[(cut + 1)...]).trimmingCharacters(in: .whitespaces)
        guard !left.isEmpty, !right.isEmpty else { return [cue] }
        let splitTime = cue.start + (cue.end - cue.start) * Double(left.count) / Double(left.count + right.count)
        return splitLong(Cue(start: cue.start, end: splitTime, text: left), maxChars: maxChars)
            + splitLong(Cue(start: splitTime, end: cue.end, text: right), maxChars: maxChars)
    }

    /// Caps implausibly long durations (Whisper often stretches a line over following silence),
    /// enforces a minimum on-screen time, and removes overlaps.
    private static func repairTiming(_ cues: inout [Cue], audioDuration: Double, secondsPerChar: Double) {
        for i in cues.indices {
            let n = Double(cues[i].text.count)
            let maxDuration = min(10.0, 1.5 + secondsPerChar * n)
            if cues[i].end - cues[i].start > maxDuration { cues[i].end = cues[i].start + maxDuration }
            if cues[i].end <= cues[i].start { cues[i].end = cues[i].start + 1.0 }
        }
        for i in cues.indices {
            let nextStart = i + 1 < cues.count ? cues[i + 1].start : audioDuration
            let minEnd = cues[i].start + 1.0
            if cues[i].end < minEnd { cues[i].end = min(minEnd, max(cues[i].end, nextStart - 0.05)) }
            if cues[i].end > nextStart - 0.05, nextStart - 0.05 > cues[i].start + 0.3 {
                cues[i].end = nextStart - 0.05
            }
            cues[i].end = min(cues[i].end, audioDuration)
        }
    }
}
