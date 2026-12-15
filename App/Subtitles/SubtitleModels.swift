import Foundation

/// One subtitle line.
struct Cue: Equatable {
    var start: Double
    var end: Double
    var text: String
}

/// A raw Whisper segment with its confidence signals, before cleanup.
struct RawSegment {
    var start: Double
    var end: Double
    var text: String
    var avgLogprob: Double
    var noSpeechProb: Double
    var compressionRatio: Double
}

struct SubtitleError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Translation service the user picks in Settings.
enum TranslationProvider: String, CaseIterable, Identifiable, Codable {
    case anthropic, openai, gemini
    /// Offline: Whisper translates the speech straight to English on this Mac.
    case whisper
    /// Offline: a local model served by Ollama (ollama.com) on this Mac.
    case ollama

    var id: String { rawValue }

    /// Runs on this Mac: no API key, no consent prompt, nothing leaves the computer.
    var isLocal: Bool { self == .whisper || self == .ollama }

    var displayName: String {
        switch self {
        case .anthropic: "Claude (Anthropic)"
        case .openai: "OpenAI GPT"
        case .gemini: "Google Gemini"
        case .whisper: "Whisper on this Mac (offline)"
        case .ollama: "Ollama on this Mac (offline)"
        }
    }

    var defaultModel: String {
        switch self {
        case .anthropic: "claude-sonnet-5-5"
        case .openai: "gpt-5"
        case .gemini: "gemini-2.5-flash"
        case .whisper: ""
        // An "abliterated" (refusal-free) Qwen 3; any model pulled into Ollama works.
        case .ollama: "huihui_ai/qwen3-abliterated:14b"
        }
    }

    var keyHint: String {
        switch self {
        case .anthropic: "console.anthropic.com → API Keys"
        case .openai: "platform.openai.com → API keys"
        case .gemini: "aistudio.google.com → Get API key"
        case .whisper: ""
        case .ollama: ""
        }
    }
}

/// On-device speech models (WhisperKit Core ML builds).
enum WhisperModelChoice: String, CaseIterable, Identifiable, Codable {
    case turbo = "openai_whisper-large-v3-v20240930_turbo"
    case compressed = "openai_whisper-large-v3-v20240930_626MB"
    case small = "openai_whisper-small"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .turbo: "Large v3 Turbo — balanced (recommended)"
        case .compressed: "Large v3 compressed — most accurate, slower"
        case .small: "Small — fastest, least accurate"
        }
    }
}

enum Languages {
    /// Whisper language code ("ja") → English name ("Japanese").
    static func name(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code.uppercased()
    }

    /// Whisper (ISO 639-1) code → ISO 639-2 code used in MP4/MKV track tags.
    static func iso6392(_ code: String) -> String {
        let table: [String: String] = [
            "en": "eng", "ja": "jpn", "zh": "zho", "yue": "yue", "ko": "kor", "es": "spa", "fr": "fra",
            "de": "deu", "it": "ita", "pt": "por", "ru": "rus", "ar": "ara", "hi": "hin", "gu": "guj",
            "bn": "ben", "ta": "tam", "te": "tel", "mr": "mar", "ur": "urd", "pa": "pan", "th": "tha",
            "vi": "vie", "id": "ind", "ms": "msa", "tl": "tgl", "tr": "tur", "nl": "nld", "pl": "pol",
            "uk": "ukr", "cs": "ces", "sv": "swe", "no": "nor", "da": "dan", "fi": "fin", "el": "ell",
            "he": "heb", "fa": "fas", "hu": "hun", "ro": "ron",
        ]
        return table[code] ?? "und"
    }

    /// Languages written without spaces, where subtitle lines are measured in characters.
    static func isCJK(_ code: String) -> Bool {
        ["ja", "zh", "yue", "ko"].contains(code)
    }
}
