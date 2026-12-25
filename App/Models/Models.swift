import Foundation
import Observation

// MARK: - Persisted records

enum DownloadStatus: String, Codable, CaseIterable {
    case queued        // waiting for a free slot in its queue
    case connecting
    case downloading
    case processing    // FFmpeg is merging / converting
    case recording     // live stream being recorded
    case paused
    case completed
    case failed

    var isActive: Bool { [.connecting, .downloading, .processing, .recording].contains(self) }
    var isFinished: Bool { self == .completed }
    var canResume: Bool { [.paused, .failed].contains(self) }

    var label: String {
        switch self {
        case .queued: "Queued"
        case .connecting: "Connecting…"
        case .downloading: "Downloading"
        case .processing: "Processing"
        case .recording: "Recording"
        case .paused: "Paused"
        case .completed: "Completed"
        case .failed: "Failed"
        }
    }
}

enum DownloadKind: String, Codable {
    case file          // plain HTTP(S) download, segmented when possible
    case hls           // .m3u8 stream (on demand), merged with FFmpeg
    case dash          // .mpd stream (on demand), merged with FFmpeg
    case live          // live HLS/DASH stream, recorded until stopped
}

enum AudioFormat: String, Codable, CaseIterable, Identifiable {
    case m4a, mp3
    var id: String { rawValue }
}

/// One contiguous byte range of a file and how much of it has arrived.
struct Segment: Codable, Equatable {
    var start: Int64
    var end: Int64        // inclusive
    var received: Int64 = 0

    var length: Int64 { end - start + 1 }
    var next: Int64 { start + received }
    var remaining: Int64 { max(0, length - received) }
    var isDone: Bool { received >= length }
}

struct DownloadRecord: Codable, Identifiable, Equatable {
    var id = UUID()
    var url: String
    var fileName: String
    var directory: String
    var categoryID: UUID?
    var queueID: UUID?
    var status: DownloadStatus = .queued
    var kind: DownloadKind = .file
    var audioOnly = false
    var audioFormat: AudioFormat = .m4a

    var totalBytes: Int64?
    var receivedBytes: Int64 = 0
    var segments: [Segment] = []
    var acceptsRanges = false
    var etag: String?
    var lastModified: String?

    var referrer: String?
    var userAgent: String?
    var cookies: String?
    var pageURL: String?
    var pageTitle: String?

    // Metadata written into finished video/audio files (optional so older saved state still loads).
    var videoTitle: String?
    var posterURL: String?
    var details: [String: String]?
    var embedMetadata: Bool?

    // Subtitles (optional so older saved state still loads).
    /// Create subtitles automatically when the download finishes.
    var wantsSubtitles: Bool?
    /// Whisper code of the detected spoken language, once subtitles exist.
    var subtitleLanguage: String?
    /// .srt files written next to the video.
    var subtitleFiles: [String]?
    /// An English soundtrack from VoiceStudio has been added.
    var dubbed: Bool?

    var maxConnections: Int = 8
    /// Bytes per second; 0 means no per-download limit.
    var speedLimit: Int64 = 0

    var createdAt = Date()
    var completedAt: Date?
    var errorMessage: String?

    var fileURL: URL { URL(fileURLWithPath: directory).appendingPathComponent(fileName) }
    var partURL: URL { URL(fileURLWithPath: directory).appendingPathComponent(".\(fileName).cascadepart") }
}

struct DownloadCategory: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var symbol: String
    var extensions: [String]
    var folder: String

    static func defaults(base: URL) -> [DownloadCategory] {
        func f(_ name: String) -> String { base.appendingPathComponent(name).path }
        return [
            DownloadCategory(name: "Video", symbol: "film", extensions: ["mp4", "mkv", "mov", "avi", "webm", "m4v", "wmv", "flv", "ts", "3gp"], folder: f("Video")),
            DownloadCategory(name: "Music", symbol: "music.note", extensions: ["mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff"], folder: f("Music")),
            DownloadCategory(name: "Documents", symbol: "doc.text", extensions: ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "pages", "numbers", "key", "epub", "csv"], folder: f("Documents")),
            DownloadCategory(name: "Compressed", symbol: "doc.zipper", extensions: ["zip", "rar", "7z", "tar", "gz", "bz2", "xz", "tgz"], folder: f("Compressed")),
            DownloadCategory(name: "Programs", symbol: "app.badge", extensions: ["dmg", "pkg", "app", "exe", "msi", "iso", "img", "deb", "rpm", "apk"], folder: f("Programs")),
            DownloadCategory(name: "Images", symbol: "photo", extensions: ["jpg", "jpeg", "png", "gif", "webp", "heic", "svg", "tiff", "bmp", "raw"], folder: f("Images")),
        ]
    }
}

enum AfterQueueAction: String, Codable, CaseIterable, Identifiable {
    case nothing, quitApp, sleep, shutDown
    var id: String { rawValue }
    var label: String {
        switch self {
        case .nothing: "Do nothing"
        case .quitApp: "Quit Cascade"
        case .sleep: "Put Mac to sleep"
        case .shutDown: "Shut down Mac"
        }
    }

    /// The actions this build can perform (the App Store build can't sleep or shut down the Mac).
    static var available: [AfterQueueAction] {
        Edition.hasPowerActions ? allCases : [.nothing, .quitApp]
    }
}

struct QueueSchedule: Codable, Equatable {
    var enabled = false
    /// Minutes after midnight.
    var startMinute = 2 * 60
    var stopEnabled = false
    var stopMinute = 7 * 60
    /// 1 = Sunday … 7 = Saturday (Calendar weekday numbering). Empty = every day.
    var weekdays: Set<Int> = []
}

struct DownloadQueue: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var maxConcurrent: Int = 3
    var schedule = QueueSchedule()
    var afterAction: AfterQueueAction = .nothing
    /// Manual queues only start when you press Start or their schedule fires.
    /// The main queue starts downloads as soon as they're added.
    var isMain = false

    static func == (lhs: DownloadQueue, rhs: DownloadQueue) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct AppSettings: Codable, Equatable {
    var defaultConnections = 8
    /// Bytes per second across all downloads; 0 = unlimited.
    var globalSpeedLimit: Int64 = 0
    var speedLimitEnabled = false
    var baseFolder: String = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Cascade").path
    var useCategoryFolders = true
    var showDialogForBrowserDownloads = true
    var clipboardMonitoring = false
    var clipboardExtensions: [String] = ["zip", "dmg", "pkg", "iso", "mp4", "mkv", "mp3", "pdf", "rar", "7z", "m3u8"]
    var maxRetries = 5
    var ffmpegPathOverride: String = ""
    /// Write the page title, poster and page details into downloaded videos.
    var embedMetadata = true

    // Subtitles
    var whisperModel: WhisperModelChoice = .turbo
    var translationProvider: TranslationProvider = .anthropic
    /// Provider rawValue → model name; empty or missing means the provider's default.
    var translationModels: [String: String] = [:]
    var translateToEnglish = true
    /// Merge the subtitles into the video as soft tracks (the .srt files are always kept).
    var embedSubtitles = true
    /// Word-for-word transcripts: never mask or soften profanity or explicit speech, keep fillers,
    /// moans and repeated words, and keep quiet or breathy lines instead of dropping them.
    var verbatimTranscripts = true
    /// Optional words or names that help Whisper spell things right (Buzz's "initial prompt").
    var speechPrompt = ""
    /// Voice for English dubs: a voice saved in VoiceStudio, empty for its included voice,
    /// or `VoiceStudio.copySpeakers`.
    var dubVoice = ""
    /// Its name, shown in Settings while VoiceStudio is closed.
    var dubVoiceName = ""

    func translationModel(for provider: TranslationProvider) -> String {
        let value = translationModels[provider.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? provider.defaultModel : value
    }

    enum CodingKeys: String, CodingKey {
        case defaultConnections, globalSpeedLimit, speedLimitEnabled, baseFolder, useCategoryFolders
        case showDialogForBrowserDownloads, clipboardMonitoring, clipboardExtensions, maxRetries
        case ffmpegPathOverride, embedMetadata
        case whisperModel, translationProvider, translationModels, translateToEnglish, embedSubtitles
        case verbatimTranscripts, speechPrompt, dubVoice, dubVoiceName
    }
}

extension AppSettings {
    /// Missing keys fall back to defaults, so adding a setting never wipes saved state.
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        defaultConnections = try c.decodeIfPresent(Int.self, forKey: .defaultConnections) ?? defaultConnections
        globalSpeedLimit = try c.decodeIfPresent(Int64.self, forKey: .globalSpeedLimit) ?? globalSpeedLimit
        speedLimitEnabled = try c.decodeIfPresent(Bool.self, forKey: .speedLimitEnabled) ?? speedLimitEnabled
        baseFolder = try c.decodeIfPresent(String.self, forKey: .baseFolder) ?? baseFolder
        useCategoryFolders = try c.decodeIfPresent(Bool.self, forKey: .useCategoryFolders) ?? useCategoryFolders
        showDialogForBrowserDownloads = try c.decodeIfPresent(Bool.self, forKey: .showDialogForBrowserDownloads) ?? showDialogForBrowserDownloads
        clipboardMonitoring = try c.decodeIfPresent(Bool.self, forKey: .clipboardMonitoring) ?? clipboardMonitoring
        clipboardExtensions = try c.decodeIfPresent([String].self, forKey: .clipboardExtensions) ?? clipboardExtensions
        maxRetries = try c.decodeIfPresent(Int.self, forKey: .maxRetries) ?? maxRetries
        ffmpegPathOverride = try c.decodeIfPresent(String.self, forKey: .ffmpegPathOverride) ?? ffmpegPathOverride
        embedMetadata = try c.decodeIfPresent(Bool.self, forKey: .embedMetadata) ?? embedMetadata
        whisperModel = (try? c.decodeIfPresent(WhisperModelChoice.self, forKey: .whisperModel)) ?? whisperModel
        translationProvider = (try? c.decodeIfPresent(TranslationProvider.self, forKey: .translationProvider)) ?? translationProvider
        translationModels = try c.decodeIfPresent([String: String].self, forKey: .translationModels) ?? translationModels
        translateToEnglish = try c.decodeIfPresent(Bool.self, forKey: .translateToEnglish) ?? translateToEnglish
        embedSubtitles = try c.decodeIfPresent(Bool.self, forKey: .embedSubtitles) ?? embedSubtitles
        verbatimTranscripts = try c.decodeIfPresent(Bool.self, forKey: .verbatimTranscripts) ?? verbatimTranscripts
        speechPrompt = try c.decodeIfPresent(String.self, forKey: .speechPrompt) ?? speechPrompt
        dubVoice = try c.decodeIfPresent(String.self, forKey: .dubVoice) ?? dubVoice
        dubVoiceName = try c.decodeIfPresent(String.self, forKey: .dubVoiceName) ?? dubVoiceName
    }
}

// MARK: - Runtime model

@Observable
final class DownloadItem: Identifiable {
    var record: DownloadRecord
    /// Bytes per second, averaged over the last few seconds.
    var speed: Double = 0
    var activeConnections = 0
    /// 0…1 for FFmpeg jobs whose duration is known.
    var mediaProgress: Double?
    /// Seconds recorded so far for live streams.
    var recordedSeconds: Double = 0
    /// What the subtitle job is doing right now (nil when idle).
    var subtitleStage: String?
    var subtitleProgress: Double?

    var id: UUID { record.id }

    init(record: DownloadRecord) {
        self.record = record
    }

    var progress: Double? {
        if let mediaProgress { return mediaProgress }
        guard let total = record.totalBytes, total > 0 else { return nil }
        return min(1, Double(record.receivedBytes) / Double(total))
    }

    var eta: TimeInterval? {
        guard record.status == .downloading, speed > 1,
              let total = record.totalBytes else { return nil }
        return Double(total - record.receivedBytes) / speed
    }
}
