import Foundation

/// Fetches stream segments one at a time over its own network connection, appending to a
/// file so an interrupted segment continues where it stopped instead of starting again.
///
/// Each fetcher has its own URLSession: with a shared one, HTTP/2 servers would carry every
/// segment over a single TCP connection.
final class SegmentFetcher: NSObject, URLSessionDataDelegate {
    /// What is known about a partly downloaded segment.
    struct Partial {
        var received: Int64 = 0
        var etag: String?
        /// Size of the whole resource on the server.
        var total: Int64?
        var canResume = false
    }

    private let limiter: SpeedLimiter
    /// Called with the number of new bytes (negative when a segment had to start again).
    private let onBytes: (Int64) -> Void
    private var session: URLSession!

    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var handle: FileHandle?
    private var partial = Partial()
    private var range: ClosedRange<Int64>?
    private var failure: Error?
    private var received: Int64 = 0
    private var generation = 0

    init(limiter: SpeedLimiter, onBytes: @escaping (Int64) -> Void) {
        self.limiter = limiter
        self.onBytes = onBytes
        super.init()
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = 1
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    /// Must be called when done: a URLSession keeps its delegate alive until then.
    func invalidate() { session.invalidateAndCancel() }

    /// Identifies the running request and its byte count, for `StallDetector`.
    var activity: (generation: Int, bytes: Int64)? {
        lock.withLock { task == nil ? nil : (generation, received) }
    }

    /// Drops the current connection; `fetch` throws and the caller retries.
    func reconnect(generation: Int) {
        let stuck = lock.withLock { generation == self.generation ? task : nil }
        stuck?.cancel()
    }

    /// Downloads (the rest of) `request` into `file`. `partial` is updated even when it throws.
    func fetch(_ base: URLRequest, range: ClosedRange<Int64>?, to file: URL, partial: inout Partial) async throws {
        if partial.received > 0 && !partial.canResume {
            onBytes(-partial.received)
            partial = Partial()
        }
        var request = base
        let start = (range?.lowerBound ?? 0) + partial.received
        if let range {
            if start > range.upperBound { return }
            request.setValue("bytes=\(start)-\(range.upperBound)", forHTTPHeaderField: "Range")
        } else if partial.received > 0 {
            if partial.received == partial.total { return }
            request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
        }
        if partial.received > 0, let etag = partial.etag {
            request.setValue(etag, forHTTPHeaderField: "If-Range")
        }

        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(partial.received))

        let task = session.dataTask(with: request)
        lock.withLock {
            self.task = task
            self.handle = handle
            self.partial = partial
            self.range = range
            failure = nil
            received = 0
            generation += 1
        }
        defer {
            partial = lock.withLock {
                self.task = nil
                self.handle = nil
                return self.partial
            }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { self.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        var restarted: Int64 = 0
        lock.lock()
        let offset = (range?.lowerBound ?? 0) + partial.received
        switch http.statusCode {
        case 206:
            let (start, total) = Self.contentRange(http)
            if start != offset || (partial.total != nil && total != nil && partial.total != total) {
                // Not the bytes that were asked for: start this segment again.
                failure = DownloadError.other("The server sent the wrong part of the stream.")
                partial.canResume = false
            } else {
                partial.total = total ?? partial.total
                partial.canResume = true
            }
        case 200..<300:
            if range != nil {
                failure = DownloadError.notRangeable
            } else {
                // The whole segment, even if only the rest was requested.
                restarted = partial.received
                partial.received = 0
                try? handle?.truncate(atOffset: 0)
                partial.total = http.expectedContentLength > 0 ? http.expectedContentLength : nil
                // Worth trying even if the server doesn't say: one that can't just sends it all again.
                partial.canResume = partial.total != nil
                    && http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() != "none"
            }
        case 416:
            partial.canResume = false
            failure = DownloadError.httpStatus(416)
        default:
            failure = DownloadError.httpStatus(http.statusCode)
        }
        if http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity" != "identity" {
            partial.canResume = false // byte positions refer to the compressed data
            partial.total = nil
        }
        if failure == nil {
            let etag = http.value(forHTTPHeaderField: "ETag")
            partial.etag = etag?.hasPrefix("W/") == true ? nil : etag
        }
        let failed = failure != nil
        lock.unlock()
        if restarted > 0 { onBytes(-restarted) }
        completionHandler(failed ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard failure == nil, let handle else { lock.unlock(); return }
        do {
            try handle.seek(toOffset: UInt64(partial.received))
            try handle.write(contentsOf: data)
        } catch {
            failure = error
            lock.unlock()
            dataTask.cancel()
            return
        }
        partial.received += Int64(data.count)
        received += Int64(data.count)
        lock.unlock()
        onBytes(Int64(data.count))

        let delay = limiter.delay(for: data.count)
        if delay > 0.01 {
            dataTask.suspend()
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { dataTask.resume() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result = failure ?? error
        let waiting = continuation
        continuation = nil
        lock.unlock()
        if let result { waiting?.resume(throwing: result) } else { waiting?.resume() }
    }

    /// "bytes 100-199/5000" → (100, 5000)
    static func contentRange(_ http: HTTPURLResponse) -> (start: Int64?, total: Int64?) {
        guard let value = http.value(forHTTPHeaderField: "Content-Range")?.lowercased(), value.hasPrefix("bytes ") else { return (nil, nil) }
        let parts = value.dropFirst(6).split(separator: "/")
        return (parts.first?.split(separator: "-").first.flatMap { Int64($0) }, parts.count > 1 ? Int64(parts[1]) : nil)
    }
}
