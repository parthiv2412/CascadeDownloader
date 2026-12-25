import Foundation

protocol SegmentedDownloadDelegate: AnyObject {
    /// Called on the main queue, at most a few times per second.
    func segmentedDownload(_ download: SegmentedDownload, didUpdate snapshot: SegmentedDownload.Snapshot)
    /// Called on the main queue once, when the download finishes or fails (not when paused).
    func segmentedDownload(_ download: SegmentedDownload, didFinish result: Result<URL, Error>)
}

/// Downloads one file over several parallel connections, the way IDM does:
///
/// * The file is split into byte ranges, each fetched by its own connection.
///   Every connection uses its own URLSession so that HTTP/2 servers don't
///   multiplex them onto a single TCP connection.
/// * When a connection finishes early it takes over half of the largest
///   remaining range ("dynamic segmentation"), so all connections stay busy
///   until the end.
/// * Progress per range is reported so the manager can persist it and resume
///   after a pause, crash or reboot.
/// * Failed ranges are retried with exponential backoff; ones that made progress straight away.
/// * Connections that slow to a trickle are replaced, and servers that refuse extra
///   connections get fewer.
final class SegmentedDownload: NSObject, URLSessionDataDelegate {

    struct Snapshot {
        var receivedBytes: Int64
        var totalBytes: Int64?
        var segments: [Segment]
        var connections: Int
    }

    let id: UUID
    weak var delegate: SegmentedDownloadDelegate?

    private var record: DownloadRecord
    private let queue: DispatchQueue
    private let operationQueue = OperationQueue()
    private let globalLimiter: SpeedLimiter
    private let localLimiter: SpeedLimiter
    private let maxRetries: Int

    private var segments: [Segment] = []
    private var fileHandle: FileHandle?
    private var running: [ObjectIdentifier: (task: URLSessionDataTask, session: URLSession, segment: Int)] = [:]
    private var retryCount: [Int: Int] = [:]
    private var waitingRetry: Set<Int> = []
    private var stopped = false
    private var finished = false
    private var lastReport = Date.distantPast
    /// Bytes each running connection has received.
    private var connectionBytes: [ObjectIdentifier: Int64] = [:]
    private lazy var stalls = StallDetector<ObjectIdentifier>(connections: record.maxConnections, total: totalReceived)
    private var totalReceived: Int64 { segments.reduce(0) { $0 + $1.received } }
    private var watchdog: DispatchSourceTimer?
    /// How many connections the server seems to allow right now.
    private var allowedConnections = Int.max
    private var lastRefusal = Date.distantPast

    /// Smallest range worth giving its own connection.
    private let minSegmentSize: Int64 = 512 * 1024
    /// Used when the server can't do ranges or didn't say how big the file is.
    private var singleStream: Bool { !record.acceptsRanges || record.totalBytes == nil }

    init(record: DownloadRecord, globalLimiter: SpeedLimiter, maxRetries: Int) {
        self.id = record.id
        self.record = record
        self.globalLimiter = globalLimiter
        self.localLimiter = SpeedLimiter(bytesPerSecond: record.speedLimit)
        self.maxRetries = maxRetries
        self.queue = DispatchQueue(label: "cascade.download.\(record.id.uuidString)")
        super.init()
        operationQueue.underlyingQueue = queue
        operationQueue.maxConcurrentOperationCount = 1
    }

    // MARK: Control

    func start() {
        queue.async { self.begin() }
    }

    /// Stops all connections and returns the progress so it can be saved.
    @discardableResult
    func pause() -> Snapshot {
        queue.sync {
            stopped = true
            for entry in running.values {
                entry.task.cancel()
                entry.session.invalidateAndCancel()
            }
            running.removeAll()
            watchdog?.cancel()
            try? fileHandle?.synchronize()
            try? fileHandle?.close()
            fileHandle = nil
            return makeSnapshot()
        }
    }

    func setSpeedLimit(_ bytesPerSecond: Int64) {
        localLimiter.setLimit(bytesPerSecond)
    }

    // MARK: Setup

    private func begin() {
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: record.directory, withIntermediateDirectories: true)
            let part = record.partURL
            let resuming = !record.segments.isEmpty && fm.fileExists(atPath: part.path) && !singleStream

            if resuming {
                segments = record.segments
            } else {
                if fm.fileExists(atPath: part.path) { try fm.removeItem(at: part) }
                segments = planSegments()
            }
            if !fm.fileExists(atPath: part.path) {
                fm.createFile(atPath: part.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: part)
            if let total = record.totalBytes, !singleStream {
                // Sparse on APFS, so this costs no real disk space up front.
                try handle.truncate(atOffset: UInt64(total))
            } else if !resuming {
                try handle.truncate(atOffset: 0)
            }
            fileHandle = handle
        } catch {
            fail(error)
            return
        }

        if segments.allSatisfy(\.isDone) {
            complete()
            return
        }
        fillConnections()
        startWatchdog()
        report(force: true)
    }

    /// Every few seconds: replaces stuck connections and tries one more after a refusal.
    private func startWatchdog() {
        guard !singleStream, !stopped, !finished else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = StallDetector<ObjectIdentifier>.interval
        _ = stalls // starts counting now
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped, !self.finished, !self.singleStream else { return }
            if self.globalLimiter.isLimited || self.localLimiter.isLimited {
                self.stalls.reset(total: self.totalReceived) // slow on purpose
            } else {
                for key in self.stalls.check(self.connectionBytes, total: self.totalReceived) { self.running[key]?.task.cancel() }
            }
            if self.allowedConnections < self.record.maxConnections, Date().timeIntervalSince(self.lastRefusal) > 10 {
                self.allowedConnections += 1
                self.lastRefusal = Date()
                self.fillConnections()
            }
        }
        timer.resume()
        watchdog = timer
    }

    private func planSegments() -> [Segment] {
        guard !singleStream, let total = record.totalBytes, total > 0 else {
            return [Segment(start: 0, end: (record.totalBytes ?? Int64.max / 2) - 1)]
        }
        let wanted = max(1, min(Int64(record.maxConnections), total / minSegmentSize))
        let size = total / wanted
        return (0..<wanted).map { i in
            let start = i * size
            let end = (i == wanted - 1) ? total - 1 : start + size - 1
            return Segment(start: start, end: end)
        }
    }

    // MARK: Connections

    private func segmentIsBusy(_ index: Int) -> Bool {
        waitingRetry.contains(index) || running.values.contains { $0.segment == index }
    }

    /// Starts connections for unfinished ranges, then splits big ranges to use spare slots.
    private func fillConnections() {
        guard !stopped, !finished else { return }
        let limit = singleStream ? 1 : max(1, min(record.maxConnections, allowedConnections))

        for index in segments.indices where running.count < limit {
            if !segments[index].isDone && !segmentIsBusy(index) {
                launch(segment: index)
            }
        }
        guard !singleStream else { return }
        while running.count < limit, let index = splitLargestSegment() {
            launch(segment: index)
        }
    }

    /// Halves the busy range with the most bytes left. Returns the new range's index.
    private func splitLargestSegment() -> Int? {
        let candidates = segments.indices.filter { segmentIsBusy($0) && !segments[$0].isDone }
        guard let largest = candidates.max(by: { segments[$0].remaining < segments[$1].remaining }),
              segments[largest].remaining >= minSegmentSize * 2 else { return nil }

        let old = segments[largest]
        let mid = old.next + old.remaining / 2
        segments[largest].end = mid - 1
        segments.append(Segment(start: mid, end: old.end))
        return segments.count - 1
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: operationQueue)
    }

    private func launch(segment index: Int) {
        guard let url = URL(string: record.url) else { fail(DownloadError.badURL); return }
        var request = RequestBuilder.request(for: url, record: record)

        if singleStream {
            // Can't resume without ranges: always start again from byte 0.
            segments[index].received = 0
            try? fileHandle?.truncate(atOffset: 0)
        } else {
            let seg = segments[index]
            request.setValue("bytes=\(seg.next)-\(seg.end)", forHTTPHeaderField: "Range")
            // Servers must ignore ranges for weak ETags in If-Range, which would leave one connection.
            if let etag = record.etag, !etag.hasPrefix("W/") {
                request.setValue(etag, forHTTPHeaderField: "If-Range")
            } else if let modified = record.lastModified {
                request.setValue(modified, forHTTPHeaderField: "If-Range")
            }
        }

        let session = makeSession()
        let task = session.dataTask(with: request)
        running[ObjectIdentifier(task)] = (task, session, index)
        connectionBytes[ObjectIdentifier(task)] = 0
        task.resume()
    }

    // MARK: URLSessionDataDelegate (runs on `queue`)

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let entry = running[ObjectIdentifier(dataTask)], let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }

        switch http.statusCode {
        case 206:
            completionHandler(.allow)
        case 200:
            if singleStream || (segments.count == 1 && segments[entry.segment].next == 0) {
                completionHandler(.allow)
            } else {
                // The server ignored our Range header (or If-Range said the file changed).
                completionHandler(.cancel)
                fallBackToSingleStream()
            }
        default:
            completionHandler(.cancel)
            // didCompleteWithError will run and handle the retry or failure.
            lastHTTPStatus[ObjectIdentifier(dataTask)] = http.statusCode
        }
    }

    private var lastHTTPStatus: [ObjectIdentifier: Int] = [:]

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !stopped, let entry = running[ObjectIdentifier(dataTask)], let handle = fileHandle else { return }
        let index = entry.segment
        let seg = segments[index]
        let writable = singleStream ? data.count : Int(min(Int64(data.count), seg.remaining))
        guard writable > 0 else {
            dataTask.cancel()
            return
        }
        do {
            try handle.seek(toOffset: UInt64(seg.next))
            try handle.write(contentsOf: data.prefix(writable))
        } catch {
            fail(error)
            return
        }
        segments[index].received += Int64(writable)
        connectionBytes[ObjectIdentifier(dataTask), default: 0] += Int64(writable)

        if !singleStream && segments[index].isDone {
            // This range is complete (it may have been shortened by a split).
            dataTask.cancel()
        } else {
            throttle(dataTask, bytes: writable)
        }
        report()
    }

    private func throttle(_ task: URLSessionDataTask, bytes: Int) {
        let delay = max(globalLimiter.delay(for: bytes), localLimiter.delay(for: bytes))
        guard delay > 0.01 else { return }
        task.suspend()
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped, self.running[ObjectIdentifier(task)] != nil else { return }
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let key = ObjectIdentifier(task)
        let gained = connectionBytes.removeValue(forKey: key) ?? 0
        guard let entry = running.removeValue(forKey: key) else {
            session.finishTasksAndInvalidate()
            return
        }
        session.finishTasksAndInvalidate()
        guard !stopped, !finished else { return }

        let index = entry.segment
        let status = lastHTTPStatus.removeValue(forKey: key)

        let succeeded: Bool
        if singleStream {
            succeeded = error == nil && status == nil
            if succeeded {
                // Size was unknown or untrusted: the file is exactly what we received.
                let received = segments[index].received
                segments[index].end = received - 1
                record.totalBytes = received
                try? fileHandle?.truncate(atOffset: UInt64(received))
            }
        } else {
            succeeded = segments[index].isDone
        }

        if succeeded {
            retryCount[index] = 0
            if segments.allSatisfy(\.isDone) && running.isEmpty {
                complete()
            } else {
                fillConnections()
            }
            return
        }

        // Refused while other connections work: the server wants fewer of them. The range
        // is picked up again when one of the others finishes.
        if let status, [403, 429, 503, 509].contains(status), !running.isEmpty,
           status != 403 || totalReceived > 0 {
            allowedConnections = running.count
            lastRefusal = Date()
            return
        }

        // Permanent client errors: give up straight away.
        if let status, (400..<500).contains(status), status != 408, status != 429 {
            fail(DownloadError.httpStatus(status))
            return
        }

        // Only failures in a row without any data count towards giving up.
        let attempts = gained > 0 && !singleStream ? 0 : (retryCount[index] ?? 0) + 1
        retryCount[index] = attempts
        if attempts > maxRetries {
            let finalError: Error
            if let status {
                finalError = DownloadError.httpStatus(status)
            } else if let error {
                finalError = error
            } else {
                finalError = DownloadError.other("Connection failed.")
            }
            fail(finalError)
            return
        }
        // If other connections are still working, let them absorb this range instead of
        // hammering the server; otherwise retry after a backoff.
        waitingRetry.insert(index)
        let backoff = attempts == 0 ? 0.3 : min(30, pow(2, Double(attempts - 1)))
        queue.asyncAfter(deadline: .now() + backoff) { [weak self] in
            guard let self, !self.stopped, !self.finished else { return }
            self.waitingRetry.remove(index)
            if !self.segments[index].isDone { self.launch(segment: index) }
            self.fillConnections()
        }
        report(force: true)
    }

    // MARK: Fallback, completion, failure

    private func fallBackToSingleStream() {
        for entry in running.values {
            entry.task.cancel()
            entry.session.invalidateAndCancel()
        }
        running.removeAll()
        waitingRetry.removeAll()
        record.acceptsRanges = false
        segments = [Segment(start: 0, end: (record.totalBytes ?? Int64.max / 2) - 1)]
        try? fileHandle?.truncate(atOffset: 0)
        fillConnections()
    }

    private func complete() {
        guard !finished else { return }
        finished = true
        watchdog?.cancel()
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil

        let fm = FileManager.default
        let destination = FileNaming.uniqueURL(for: record.fileURL)
        do {
            try fm.moveItem(at: record.partURL, to: destination)
        } catch {
            finishOnMain(.failure(error))
            return
        }
        report(force: true)
        finishOnMain(.success(destination))
    }

    private func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        watchdog?.cancel()
        for entry in running.values {
            entry.task.cancel()
            entry.session.invalidateAndCancel()
        }
        running.removeAll()
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil
        report(force: true)
        finishOnMain(.failure(error))
    }

    private func finishOnMain(_ result: Result<URL, Error>) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.segmentedDownload(self, didFinish: result)
        }
    }

    private func makeSnapshot() -> Snapshot {
        let received = segments.reduce(Int64(0)) { $0 + $1.received }
        return Snapshot(receivedBytes: received,
                        totalBytes: record.totalBytes,
                        segments: singleStream ? [] : segments,
                        connections: running.count)
    }

    private func report(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) > 0.25 else { return }
        lastReport = now
        let snapshot = makeSnapshot()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.segmentedDownload(self, didUpdate: snapshot)
        }
    }
}

enum FileNaming {
    /// "file.zip" → "file (1).zip" if needed.
    static func uniqueURL(for url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var n = 1
        while true {
            let name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}
