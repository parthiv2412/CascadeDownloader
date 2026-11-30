import Foundation

enum SRT {
    static func render(_ cues: [Cue]) -> String {
        var out = ""
        for (i, c) in cues.enumerated() {
            out += "\(i + 1)\n\(timestamp(c.start)) --> \(timestamp(c.end))\n\(c.text)\n\n"
        }
        return out
    }

    static func timestamp(_ t: Double) -> String {
        let ms = Int((max(0, t) * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, ms % 1000)
    }

    static func write(_ cues: [Cue], to url: URL) throws {
        try render(cues).write(to: url, atomically: true, encoding: .utf8)
    }
}
