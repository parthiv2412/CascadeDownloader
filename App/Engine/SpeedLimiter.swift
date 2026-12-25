import Foundation

/// Token-bucket rate limiter. Thread-safe.
///
/// URLSession gives no direct control over socket reads, so downloads call
/// `delay(for:)` after receiving each chunk; when it returns a positive delay the
/// caller suspends that data task and resumes it later. The effect is an average
/// rate very close to the limit (TCP windows shrink while tasks are suspended).
final class SpeedLimiter {
    private let lock = NSLock()
    private var bytesPerSecond: Double
    private var tokens: Double
    private var lastRefill = Date()

    init(bytesPerSecond: Int64 = 0) {
        self.bytesPerSecond = Double(bytesPerSecond)
        self.tokens = Double(bytesPerSecond)
    }

    /// 0 disables the limit.
    func setLimit(_ value: Int64) {
        lock.lock(); defer { lock.unlock() }
        bytesPerSecond = Double(value)
        tokens = min(tokens, bytesPerSecond)
    }

    var isLimited: Bool {
        lock.lock(); defer { lock.unlock() }
        return bytesPerSecond > 0
    }

    /// Records `count` bytes and returns how long the caller should pause
    /// before reading more (0 if no pause is needed).
    func delay(for count: Int) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        guard bytesPerSecond > 0 else { return 0 }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastRefill)
        lastRefill = now
        // Allow at most one second of burst.
        tokens = min(bytesPerSecond, tokens + elapsed * bytesPerSecond)
        tokens -= Double(count)
        if tokens >= 0 { return 0 }
        // Long enough for the debt to be repaid, or the limit would be exceeded.
        return min(10, -tokens / bytesPerSecond)
    }
}

/// Rolling average of transfer speed over a short window.
struct SpeedMeter {
    private var samples: [(time: Date, bytes: Int64)] = []
    private let window: TimeInterval = 3

    mutating func add(totalBytes: Int64, at time: Date = Date()) {
        samples.append((time, totalBytes))
        samples.removeAll { time.timeIntervalSince($0.time) > window }
    }

    var bytesPerSecond: Double {
        guard let first = samples.first, let last = samples.last,
              last.time > first.time else { return 0 }
        return Double(last.bytes - first.bytes) / last.time.timeIntervalSince(first.time)
    }

    mutating func reset() { samples.removeAll() }
}
