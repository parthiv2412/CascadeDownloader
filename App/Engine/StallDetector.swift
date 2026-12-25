import Foundation

/// Spots connections that are still open but barely moving, so they can be replaced.
///
/// A trickling connection never hits URLSession's idle timeout, yet it can hold up a whole
/// download. Every `interval` seconds, pass `check` the byte count of each running
/// connection and the number of bytes the whole download has received.
struct StallDetector<Key: Hashable> {
    static var interval: TimeInterval { 3 }
    /// Samples needed before judging a connection (3 samples = 2 intervals = 6 s).
    private let window = 3
    /// Connections faster than this are never replaced.
    private let fastEnough: Double = 100 * 1024

    private let connections: Int
    private var history: [Key: [Int64]] = [:]
    private var lastTotal: Int64
    /// Recent speed per connection. It fades slowly, so a connection that is stuck after
    /// all the others have finished is still recognized.
    private var typical: Double = 0

    init(connections: Int, total: Int64) {
        self.connections = max(1, connections)
        lastTotal = total
    }

    /// Returns the connections running at under a tenth of the usual speed.
    mutating func check(_ counts: [Key: Int64], total: Int64) -> [Key] {
        typical = max(typical * 0.9, Double(total - lastTotal) / Self.interval / Double(connections))
        lastTotal = total
        history = history.filter { counts[$0.key] != nil }
        var slow: [Key] = []
        for (key, bytes) in counts {
            var samples = history[key] ?? []
            samples.append(bytes)
            if samples.count > window { samples.removeFirst() }
            history[key] = samples
            guard samples.count == window else { continue }
            let rate = Double(samples[window - 1] - samples[0]) / (Self.interval * Double(window - 1))
            // When everything is slow, it's the server or the network and reconnecting won't help.
            if rate < typical * 0.1 && rate < fastEnough { slow.append(key) }
        }
        slow.forEach { history[$0] = nil }
        return slow
    }

    mutating func reset(total: Int64) {
        history.removeAll()
        typical = 0
        lastTotal = total
    }
}
