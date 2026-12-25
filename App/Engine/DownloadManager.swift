import AppKit
import Foundation
import Observation

/// What the Add Download dialog edits before a download is created.
struct AddDraft: Identifiable, Equatable {
    var id = UUID()
    var url: String
    var fileName: String
    var categoryID: UUID?
    var directory: String
    var queueID: UUID?
    var connections: Int
    var kind: DownloadKind = .file
    var audioOnly = false
    var audioFormat: AudioFormat = .m4a
    var referrer: String?
    var userAgent: String?
    var cookies: String?
    var pageURL: String?
    var pageTitle: String?
    var fromBrowser = false
    var videoTitle: String?
    var posterURL: String?
    var details: [String: String] = [:]
    var embedMetadata = true
    /// Detect the spoken language, write .srt files, translate to English and merge them in.
    var createSubtitles = false
}

/// Owns every download, starts and stops them, applies queues and limits,
/// and saves state. All methods must be called on the main thread.
@Observable
final class DownloadManager: SegmentedDownloadDelegate {

    // MARK: State shown in the UI

    var items: [DownloadItem] = []
    var categories: [DownloadCategory] = [] { didSet { markDirty() } }
    var queues: [DownloadQueue] = [] { didSet { markDirty() } }
    var settings = AppSettings() {
        didSet {
            applySpeedLimit()
            markDirty()
        }
    }
    /// Requests waiting for the user to confirm in the Add Download dialog.
    var pendingDrafts: [AddDraft] = []
    /// Queues the user (or the scheduler) has started. The main queue always runs.
    private(set) var runningQueues: Set<UUID> = []
    var ffmpegAvailable: Bool { FFmpegLocator.find(override: settings.ffmpegPathOverride) != nil }

    var totalSpeed: Double { items.reduce(0) { $0 + ($1.record.status == .downloading ? $1.speed : 0) } }

    // MARK: Internals

    @ObservationIgnored private let store = Store()
    @ObservationIgnored let hostToken: String
    @ObservationIgnored private let globalLimiter = SpeedLimiter()
    @ObservationIgnored private var engines: [UUID: SegmentedDownload] = [:]
    @ObservationIgnored private var mediaJobs: [UUID: FFmpegJob] = [:]
    @ObservationIgnored private var startTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var startTokens: [UUID: UUID] = [:]
    @ObservationIgnored private var taggers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private(set) lazy var subtitles = SubtitleService(manager: self)
    @ObservationIgnored private var meters: [UUID: SpeedMeter] = [:]
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var saveTimer: Timer?
    @ObservationIgnored private var loading = true
    @ObservationIgnored private lazy var probeSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    init() {
        FolderAccess.restoreAll()
        hostToken = Store.ensureHostToken()
        let state = store.load() ?? PersistedState()
        let base = URL(fileURLWithPath: state.settings.baseFolder)
        settings = state.settings
        categories = state.categories.isEmpty ? DownloadCategory.defaults(base: base) : state.categories
        queues = state.queues.isEmpty
            ? [DownloadQueue(name: "Main Queue", maxConcurrent: 4, isMain: true),
               DownloadQueue(name: "Scheduled", maxConcurrent: 2)]
            : state.queues
        items = state.downloads.map { record in
            var record = record
            // Nothing is running right after launch.
            if record.status.isActive || record.status == .queued && record.kind == .live {
                record.status = .paused
            }
            return DownloadItem(record: record)
        }
        loading = false
        applySpeedLimit()

        saveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.flushIfDirty()
        }
        NativeHostInstaller.installAll()
        DispatchQueue.main.async { self.scheduleQueues() }
    }

    var mainQueue: DownloadQueue { queues.first(where: \.isMain) ?? queues[0] }

    // MARK: Persistence

    func markDirty() {
        guard !loading else { return }
        dirty = true
    }

    private func flushIfDirty() {
        guard dirty else { return }
        dirty = false
        store.save(snapshotState())
    }

    func saveNow() {
        dirty = false
        store.save(snapshotState(), immediately: true)
    }

    private func snapshotState() -> PersistedState {
        PersistedState(downloads: items.map(\.record), categories: categories, queues: queues, settings: settings)
    }

    /// Pause everything so progress is saved, then write state. Called at quit.
    func prepareForQuit() {
        for item in items where item.record.status.isActive {
            pause(item, userInitiated: false)
        }
        saveNow()
    }

    // MARK: Incoming requests (browser extension, cascade:// URLs, clipboard)

    func handleOpenURL(_ url: URL) {
        guard let request = CascadeLink.decode(url) else { return }
        let trusted = request.token != nil && request.token == hostToken
        var links = [request.url]
        links += request.urls ?? []

        for (index, link) in links.enumerated() {
            guard let scheme = URL(string: link)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else { continue }
            var single = request
            single.url = link
            if !Edition.hasVideoGrabber {
                // App Store build: plain links only, no stream grabbing or live recording.
                if MediaInspector.looksLikeHLS(link) || MediaInspector.looksLikeDASH(link) { continue }
                single.kind = "file"
                single.mediaType = nil
                single.isLive = nil
                single.audioOnly = nil
            }
            if index > 0 { single.filename = nil }
            var draft = makeDraft(from: single)
            draft.fromBrowser = true
            if trusted && !settings.showDialogForBrowserDownloads {
                add(draft)
            } else {
                pendingDrafts.append(draft)
            }
        }
        if !pendingDrafts.isEmpty {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func presentAddDialog(url: String = "") {
        pendingDrafts.append(makeDraft(from: CascadeRequest(url: url)))
        NSApp.activate(ignoringOtherApps: true)
    }

    func makeDraft(from request: CascadeRequest) -> AddDraft {
        let kind: DownloadKind
        if request.isLive == true {
            kind = .live
        } else if request.mediaType == "hls" || MediaInspector.looksLikeHLS(request.url) {
            kind = .hls
        } else if request.mediaType == "dash" || MediaInspector.looksLikeDASH(request.url) {
            kind = .dash
        } else {
            kind = .file
        }

        var name: String
        if let given = request.filename, !given.isEmpty {
            name = HTTPProbe.sanitize(given)
        } else if kind != .file {
            name = HTTPProbe.sanitize(request.pageTitle?.isEmpty == false ? request.pageTitle! : "video")
        } else if let url = URL(string: request.url) {
            name = HTTPProbe.sanitize(url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent)
            if name == "_" || name == "download" { name = HTTPProbe.sanitize(url.host ?? "download") }
        } else {
            name = "download"
        }
        let audioOnly = request.audioOnly ?? false
        if kind != .file {
            name = Self.mediaFileName(name, audioOnly: audioOnly, format: .m4a)
        }

        let category = categorize(name)
        return AddDraft(
            url: request.url,
            fileName: name,
            categoryID: category?.id,
            directory: folder(for: category),
            queueID: mainQueue.id,
            connections: settings.defaultConnections,
            kind: kind,
            audioOnly: audioOnly,
            referrer: request.referrer ?? request.pageURL,
            userAgent: request.userAgent,
            cookies: request.cookies,
            pageURL: request.pageURL,
            pageTitle: request.pageTitle,
            videoTitle: request.pageTitle,
            posterURL: request.posterURL,
            details: request.details ?? [:],
            embedMetadata: settings.embedMetadata
        )
    }

    /// Replaces any extension with .mp4 / .m4a / .mp3 for stream downloads.
    static func mediaFileName(_ name: String, audioOnly: Bool, format: AudioFormat) -> String {
        var base = name
        let known = ["mp4", "m4a", "mp3", "m3u8", "mpd", "ts", "webm", "mkv", "mov"]
        let ext = (name as NSString).pathExtension.lowercased()
        if known.contains(ext) { base = (name as NSString).deletingPathExtension }
        let newExt = audioOnly ? format.rawValue : "mp4"
        return "\(base).\(newExt)"
    }

    func categorize(_ fileName: String) -> DownloadCategory? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        return categories.first { $0.extensions.map { $0.lowercased() }.contains(ext) }
    }

    func folder(for category: DownloadCategory?) -> String {
        if settings.useCategoryFolders, let category { return category.folder }
        return settings.baseFolder
    }

    /// Used by the Add dialog to show the size and the server's file name.
    @MainActor
    func probe(_ draft: AddDraft) async -> ProbeResult? {
        guard draft.kind == .file, let url = URL(string: draft.url) else { return nil }
        let record = DownloadRecord(url: draft.url, fileName: draft.fileName, directory: draft.directory,
                                    referrer: draft.referrer, userAgent: draft.userAgent, cookies: draft.cookies)
        return try? await HTTPProbe.probe(url, record: record, session: probeSession)
    }

    // MARK: Adding and controlling downloads

    @discardableResult
    func add(_ draft: AddDraft, startNow: Bool = true) -> DownloadItem {
        var record = DownloadRecord(url: draft.url, fileName: unusedName(draft.fileName, in: draft.directory),
                                    directory: draft.directory)
        record.categoryID = draft.categoryID
        record.queueID = draft.queueID ?? mainQueue.id
        record.kind = draft.kind
        record.audioOnly = draft.audioOnly
        record.audioFormat = draft.audioFormat
        record.referrer = draft.referrer
        record.userAgent = draft.userAgent
        record.cookies = draft.cookies
        record.pageURL = draft.pageURL
        record.pageTitle = draft.pageTitle
        record.videoTitle = draft.videoTitle
        record.posterURL = draft.posterURL
        record.details = draft.details.isEmpty ? nil : draft.details
        record.embedMetadata = draft.embedMetadata
        record.wantsSubtitles = draft.createSubtitles ? true : nil
        record.maxConnections = max(1, min(32, draft.connections))
        record.status = startNow ? .queued : .paused

        let item = DownloadItem(record: record)
        items.insert(item, at: 0)
        markDirty()
        if startNow {
            let queue = queues.first { $0.id == record.queueID }
            if queue?.isMain == true || runningQueues.contains(record.queueID!) {
                scheduleQueues()
            } else {
                // A download added to a stopped queue waits for the queue to start.
            }
        }
        return item
    }

    /// Two unfinished downloads must not share a name: they'd write to the same partial file.
    private func unusedName(_ name: String, in directory: String) -> String {
        let taken = Set(items.filter { $0.record.status != .completed }.map { $0.record.fileURL.path.lowercased() })
        let folder = URL(fileURLWithPath: directory)
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        var candidate = name
        var n = 1
        while taken.contains(folder.appendingPathComponent(candidate).path.lowercased()) {
            candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            n += 1
        }
        return candidate
    }

    func resume(_ item: DownloadItem) {
        guard item.record.status.canResume || item.record.status == .queued else { return }
        item.record.errorMessage = nil
        start(item)
    }

    func pause(_ item: DownloadItem, userInitiated: Bool = true) {
        let id = item.id
        let startTask = startTasks.removeValue(forKey: id)
        startTask?.cancel()
        startTokens[id] = nil

        if let engine = engines.removeValue(forKey: id) {
            let snap = engine.pause()
            item.record.receivedBytes = snap.receivedBytes
            item.record.segments = snap.segments
            item.record.status = .paused
        } else if let job = mediaJobs[id] {
            if item.record.kind == .live {
                // Stopping a live recording keeps what was recorded.
                job.finishGracefully()
                return
            }
            mediaJobs.removeValue(forKey: id)
            job.cancel()
            item.record.status = .paused
            item.mediaProgress = nil
        } else if startTask != nil || item.record.status == .queued || item.record.status == .connecting {
            item.record.status = .paused
        }
        item.speed = 0
        item.activeConnections = 0
        meters[id] = nil
        markDirty()
        if userInitiated { scheduleQueues() }
    }

    func remove(_ item: DownloadItem, deleteFile: Bool) {
        subtitles.cancel(item)
        pause(item, userInitiated: false)
        let fm = FileManager.default
        try? fm.removeItem(at: item.record.partURL)
        try? fm.removeItem(at: mediaPartURL(for: item.record))
        try? fm.removeItem(at: Self.ffmpegLogURL(for: item.id))
        try? fm.removeItem(at: hlsWorkDir(for: item.record))
        if deleteFile, item.record.status == .completed {
            try? fm.trashItem(at: item.record.fileURL, resultingItemURL: nil)
            for name in item.record.subtitleFiles ?? [] {
                try? fm.trashItem(at: URL(fileURLWithPath: item.record.directory).appendingPathComponent(name), resultingItemURL: nil)
            }
        }
        items.removeAll { $0.id == item.id }
        markDirty()
        scheduleQueues()
    }

    func redownload(_ item: DownloadItem) {
        pause(item, userInitiated: false)
        try? FileManager.default.removeItem(at: item.record.partURL)
        try? FileManager.default.removeItem(at: hlsWorkDir(for: item.record))
        item.record.segments = []
        item.record.receivedBytes = 0
        item.record.totalBytes = nil
        item.record.completedAt = nil
        item.record.errorMessage = nil
        item.record.status = .queued
        start(item)
    }

    func setSpeedLimit(_ item: DownloadItem, bytesPerSecond: Int64) {
        item.record.speedLimit = bytesPerSecond
        engines[item.id]?.setSpeedLimit(bytesPerSecond)
        markDirty()
    }

    func pauseAll() {
        for item in items where item.record.status.isActive || item.record.status == .queued {
            pause(item, userInitiated: false)
        }
        runningQueues.removeAll()
    }

    func resumeAll() {
        for item in items where item.record.status.canResume {
            item.record.status = .queued
        }
        runningQueues.formUnion(queues.map(\.id))
        scheduleQueues()
    }

    func clearCompleted() {
        items.removeAll { $0.record.status == .completed }
        markDirty()
    }

    // MARK: Queues

    func startQueue(_ queue: DownloadQueue) {
        runningQueues.insert(queue.id)
        for item in items where item.record.queueID == queue.id && item.record.status.canResume {
            item.record.status = .queued
        }
        scheduleQueues()
    }

    func stopQueue(_ queue: DownloadQueue) {
        runningQueues.remove(queue.id)
        for item in items where item.record.queueID == queue.id
            && (item.record.status.isActive || item.record.status == .queued) {
            pause(item, userInitiated: false)
        }
    }

    func isRunning(_ queue: DownloadQueue) -> Bool {
        queue.isMain || runningQueues.contains(queue.id)
    }

    /// Starts queued downloads in every running queue, up to each queue's limit.
    func scheduleQueues() {
        for queue in queues where isRunning(queue) {
            let members = items.filter { ($0.record.queueID ?? mainQueue.id) == queue.id }
            var active = members.filter { $0.record.status.isActive }.count
            // Oldest first.
            for item in members.reversed() where item.record.status == .queued {
                guard active < max(1, queue.maxConcurrent) else { break }
                start(item)
                active += 1
            }
        }
        checkFinishedQueues()
    }

    private func checkFinishedQueues() {
        for queue in queues where !queue.isMain && runningQueues.contains(queue.id) {
            let busy = items.contains {
                $0.record.queueID == queue.id && ($0.record.status.isActive || $0.record.status == .queued)
            }
            if !busy {
                runningQueues.remove(queue.id)
                Notifier.notify(title: "Queue finished", body: "\(queue.name) has no more downloads.")
                SystemActions.perform(queue.afterAction)
            }
        }
    }

    // MARK: Starting

    private func start(_ item: DownloadItem) {
        guard engines[item.id] == nil, mediaJobs[item.id] == nil, startTasks[item.id] == nil else { return }
        item.record.status = .connecting
        item.record.errorMessage = nil
        markDirty()

        let id = item.id
        let token = UUID()
        startTokens[id] = token
        startTasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.startTokens[id] == token {
                    self.startTasks[id] = nil
                    self.startTokens[id] = nil
                }
            }
            do {
                switch item.record.kind {
                case .file:
                    try await self.startFile(item)
                case .hls, .dash, .live:
                    try await self.startStream(item)
                }
            } catch is CancellationError {
                // paused while connecting
            } catch {
                if Task.isCancelled { return }
                self.markFailed(item, error)
            }
        }
    }

    @MainActor
    private func startFile(_ item: DownloadItem) async throws {
        guard let url = URL(string: item.record.url) else { throw DownloadError.badURL }
        let probe = try await HTTPProbe.retrying {
            try await HTTPProbe.probe(url, record: item.record, session: probeSession)
        }
        try Task.checkCancellation()

        var record = item.record
        let hadProgress = !record.segments.isEmpty || record.receivedBytes > 0
        let changed = hadProgress && (
            probe.totalBytes != record.totalBytes
            || (record.etag != nil && probe.etag != nil && record.etag != probe.etag)
            || (record.lastModified != nil && probe.lastModified != nil && record.lastModified != probe.lastModified)
            || !probe.acceptsRanges
        )
        if changed || !hadProgress {
            record.segments = []
            record.receivedBytes = 0
        }
        record.totalBytes = probe.totalBytes
        record.acceptsRanges = probe.acceptsRanges
        record.etag = probe.etag
        record.lastModified = probe.lastModified
        record.status = .downloading
        item.record = record
        markDirty()

        let engine = SegmentedDownload(record: record, globalLimiter: globalLimiter, maxRetries: settings.maxRetries)
        engine.delegate = self
        engines[item.id] = engine
        meters[item.id] = SpeedMeter()
        engine.start()
    }

    @MainActor
    private func startStream(_ item: DownloadItem) async throws {
        guard let ffmpeg = FFmpegLocator.find(override: settings.ffmpegPathOverride) else {
            throw DownloadError.ffmpegMissing
        }
        let info = try await HTTPProbe.retrying {
            try await MediaInspector.inspect(item.record, session: probeSession)
        }
        try Task.checkCancellation()

        if info.kind == .file {
            // It was a plain media file after all.
            item.record.kind = .file
            try await startFile(item)
            return
        }
        item.record.kind = info.kind
        let hlsOptions = info.isHLS ? FFmpegCapabilities.hlsOptions(for: ffmpeg) : nil

        if info.isHLS && !info.isLive {
            // On-demand HLS: fetch the segments ourselves, in parallel, then let FFmpeg
            // merge the local files. Live streams and DASH go straight to FFmpeg.
            let workDir = hlsWorkDir(for: item.record)
            let downloader = HLSDownloader(record: item.record, workDir: workDir,
                                           connections: item.record.maxConnections,
                                           maxRetries: settings.maxRetries, limiter: globalLimiter)
            let id = item.id
            item.record.status = .downloading
            item.mediaProgress = 0
            meters[id] = SpeedMeter()
            downloader.onProgress = { [weak self, weak item] progress in
                guard let self, let item, item.record.status == .downloading else { return }
                item.mediaProgress = progress.total > 0 ? Double(progress.completed) / Double(progress.total) : 0
                item.record.receivedBytes = progress.bytes
                item.activeConnections = min(item.record.maxConnections, progress.total - progress.completed)
                self.meters[id]?.add(totalBytes: progress.bytes)
                item.speed = self.meters[id]?.bytesPerSecond ?? 0
            }
            let playlist = try await downloader.run(audioOnly: item.record.audioOnly)
            try Task.checkCancellation()
            item.activeConnections = 0
            try runFFmpeg(for: item, executable: ffmpeg, input: playlist.path, isNetwork: false,
                          live: false, hlsOptions: hlsOptions, deleteInputAfter: workDir)
            return
        }

        try runFFmpeg(for: item, executable: ffmpeg, input: item.record.url, isNetwork: true,
                      live: info.isLive, hlsOptions: hlsOptions)
    }

    private func mediaPartURL(for record: DownloadRecord) -> URL {
        let ext = (record.fileName as NSString).pathExtension
        return URL(fileURLWithPath: record.directory)
            .appendingPathComponent(".\(record.fileName).cascadepart.\(ext.isEmpty ? "mp4" : ext)")
    }

    /// Where an HLS download keeps its segments until they're merged (reused on resume).
    private func hlsWorkDir(for record: DownloadRecord) -> URL {
        URL(fileURLWithPath: record.directory).appendingPathComponent(".\(record.id.uuidString).cascadehls", isDirectory: true)
    }

    /// Full ffmpeg output for a download, kept for troubleshooting.
    static func ffmpegLogURL(for id: UUID) -> URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Cascade Downloader/\(id.uuidString).log")
    }

    private func runFFmpeg(for item: DownloadItem, executable: URL, input: String,
                           isNetwork: Bool, live: Bool, hlsOptions: Set<String>? = nil,
                           deleteInputAfter: URL? = nil) throws {
        let record = item.record
        try FileManager.default.createDirectory(atPath: record.directory, withIntermediateDirectories: true)
        let part = mediaPartURL(for: record)
        try? FileManager.default.removeItem(at: part)

        let args = FFmpegArguments.common()
            + FFmpegArguments.input(url: input, record: record, isNetwork: isNetwork, hlsOptions: hlsOptions)
            + FFmpegArguments.output(record: record, live: live, to: part.path)

        let job = FFmpegJob(executable: executable, arguments: args, logURL: Self.ffmpegLogURL(for: item.id))
        let id = item.id
        item.record.status = live ? .recording : (isNetwork ? .downloading : .processing)
        item.mediaProgress = live ? nil : 0
        item.recordedSeconds = 0
        meters[id] = SpeedMeter()

        job.onProgress = { [weak self, weak item] progress in
            guard let self, let item else { return }
            item.record.receivedBytes = progress.bytes
            item.recordedSeconds = progress.seconds
            if !live, let duration = progress.duration, duration > 0 {
                item.mediaProgress = min(1, progress.seconds / duration)
            }
            self.meters[id]?.add(totalBytes: progress.bytes)
            item.speed = self.meters[id]?.bytesPerSecond ?? 0
        }
        job.onFinish = { [weak self, weak item] result in
            guard let self, let item else { return }
            self.mediaJobs[id] = nil
            item.speed = 0
            item.mediaProgress = nil
            switch result {
            case .success:
                let destination = FileNaming.uniqueURL(for: item.record.fileURL)
                do {
                    try FileManager.default.moveItem(at: part, to: destination)
                    if let input = deleteInputAfter { try? FileManager.default.removeItem(at: input) }
                    self.finishMedia(item, at: destination)
                } catch {
                    self.markFailed(item, error)
                }
            case .failure(DownloadError.cancelled):
                try? FileManager.default.removeItem(at: part)
            case .failure(let error):
                try? FileManager.default.removeItem(at: part)
                self.markFailed(item, error)
            }
        }
        mediaJobs[id] = job
        try job.start()
    }

    // MARK: Completion

    private func markCompleted(_ item: DownloadItem, at url: URL) {
        item.record.fileName = url.lastPathComponent
        item.record.directory = url.deletingLastPathComponent().path
        item.record.status = .completed
        item.record.completedAt = Date()
        item.record.segments = []
        item.record.errorMessage = nil
        item.speed = 0
        item.activeConnections = 0
        if let total = item.record.totalBytes, item.record.kind == .file { item.record.receivedBytes = total }
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 {
            item.record.receivedBytes = size
            item.record.totalBytes = size
        }
        markDirty()
        Notifier.notify(title: "Download complete", body: item.record.fileName, fileURL: url)
        if item.record.wantsSubtitles == true, SubtitleService.canTranscribe(item.record) {
            subtitles.enqueue(item)
        }
        scheduleQueues()
    }

    // MARK: Subtitles

    func createSubtitles(_ item: DownloadItem) {
        subtitles.enqueue(item)
    }

    /// Translates the existing subtitles (e.g. `video.ja.srt`) to English without transcribing again.
    func createEnglishSubtitles(_ item: DownloadItem) {
        subtitles.enqueue(item, job: .englishOnly)
    }

    /// Merges the .srt files next to the video into it, replacing its old subtitle tracks.
    func mergeSubtitles(_ item: DownloadItem) {
        subtitles.enqueue(item, job: .mergeOnly)
    }

    /// Adds an English soundtrack made by the VoiceStudio app on this Mac.
    func dubIntoEnglish(_ item: DownloadItem) {
        subtitles.enqueue(item, job: .dub)
    }

    func cancelSubtitles(_ item: DownloadItem) {
        subtitles.cancel(item)
    }

    private func markFailed(_ item: DownloadItem, _ error: Error) {
        item.record.status = .failed
        item.record.errorMessage = error.localizedDescription
        item.speed = 0
        item.activeConnections = 0
        engines[item.id] = nil
        markDirty()
        scheduleQueues()
    }

    // MARK: SegmentedDownloadDelegate (main queue)

    func segmentedDownload(_ download: SegmentedDownload, didUpdate snapshot: SegmentedDownload.Snapshot) {
        guard let item = items.first(where: { $0.id == download.id }), engines[download.id] === download else { return }
        item.record.receivedBytes = snapshot.receivedBytes
        item.record.totalBytes = snapshot.totalBytes
        item.record.segments = snapshot.segments
        item.activeConnections = snapshot.connections
        meters[item.id]?.add(totalBytes: snapshot.receivedBytes)
        item.speed = meters[item.id]?.bytesPerSecond ?? 0
        markDirty()
    }

    func segmentedDownload(_ download: SegmentedDownload, didFinish result: Result<URL, Error>) {
        guard let item = items.first(where: { $0.id == download.id }), engines[download.id] === download else { return }
        engines[item.id] = nil
        meters[item.id] = nil
        switch result {
        case .success(let url):
            if item.record.audioOnly {
                convertToAudio(item, source: url)
            } else {
                finishMedia(item, at: url)
            }
        case .failure(let error):
            markFailed(item, error)
        }
    }

    /// Writes the page title, poster and page details into a finished video or audio file
    /// (when there's something to write), then marks the download complete.
    private func finishMedia(_ item: DownloadItem, at url: URL) {
        let record = item.record
        guard Edition.hasVideoGrabber, record.embedMetadata ?? settings.embedMetadata,
              MediaTagger.canTag(url),
              MediaTagger.hasMetadata(record),
              let ffmpeg = FFmpegLocator.find(override: settings.ffmpegPathOverride) else {
            markCompleted(item, at: url)
            return
        }
        item.record.status = .processing
        item.mediaProgress = nil
        let id = item.id
        let task = Task { @MainActor [weak self, weak item] in
            let tagger = MediaTagger(ffmpeg: ffmpeg, session: self?.probeSession ?? .shared,
                                     logURL: DownloadManager.ffmpegLogURL(for: id))
            let warning = await tagger.tag(url, record: record)
            guard let self, let item else { return }
            self.taggers[id] = nil
            self.markCompleted(item, at: url)
            if let warning { item.record.errorMessage = warning }
        }
        taggers[id] = task
    }

    /// For "audio only" on a direct video file: download first, then extract audio.
    private func convertToAudio(_ item: DownloadItem, source: URL) {
        guard let ffmpeg = FFmpegLocator.find(override: settings.ffmpegPathOverride) else {
            markCompleted(item, at: source)
            item.record.errorMessage = DownloadError.ffmpegMissing.localizedDescription
            return
        }
        item.record.fileName = Self.mediaFileName(item.record.fileName, audioOnly: true, format: item.record.audioFormat)
        do {
            try runFFmpeg(for: item, executable: ffmpeg, input: source.path, isNetwork: false,
                          live: false, deleteInputAfter: source)
        } catch {
            markFailed(item, error)
        }
    }

    // MARK: Speed limit

    private func applySpeedLimit() {
        globalLimiter.setLimit(settings.speedLimitEnabled ? settings.globalSpeedLimit : 0)
    }
}
