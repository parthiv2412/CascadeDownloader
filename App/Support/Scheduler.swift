import AppKit
import Foundation

/// Starts and stops queues at their scheduled times. Checks every 20 seconds.
final class QueueScheduler {
    private weak var manager: DownloadManager?
    private var timer: Timer?
    /// "queueID-start-yyyyMMddHHmm" keys already fired, so each slot fires once.
    private var fired: Set<String> = []

    init(manager: DownloadManager) {
        self.manager = manager
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 5
    }

    private func tick(now: Date = Date()) {
        guard let manager else { return }
        let calendar = Calendar.current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: now)
        guard let hour = parts.hour, let minute = parts.minute, let weekday = parts.weekday else { return }
        let minuteOfDay = hour * 60 + minute
        let stamp = String(format: "%04d%02d%02d%04d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, minuteOfDay)

        for queue in manager.queues where queue.schedule.enabled && !queue.isMain {
            let schedule = queue.schedule
            guard schedule.weekdays.isEmpty || schedule.weekdays.contains(weekday) else { continue }

            if minuteOfDay == schedule.startMinute {
                let key = "\(queue.id)-start-\(stamp)"
                if !fired.contains(key) {
                    fired.insert(key)
                    manager.startQueue(queue)
                }
            }
            if schedule.stopEnabled && minuteOfDay == schedule.stopMinute {
                let key = "\(queue.id)-stop-\(stamp)"
                if !fired.contains(key) {
                    fired.insert(key)
                    manager.stopQueue(queue)
                }
            }
        }
        if fired.count > 500 { fired.removeAll() }
    }
}

/// Watches the clipboard for copied download links (when enabled in Settings).
final class ClipboardMonitor {
    private weak var manager: DownloadManager?
    private var timer: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var lastURL: String?

    init(manager: DownloadManager) {
        self.manager = manager
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.check() }
        timer?.tolerance = 0.5
    }

    private func check() {
        let board = NSPasteboard.general
        guard board.changeCount != lastChangeCount else { return }
        lastChangeCount = board.changeCount
        guard let manager, manager.settings.clipboardMonitoring,
              let text = board.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.contains(where: \.isWhitespace),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              text != lastURL else { return }

        let ext = url.pathExtension.lowercased()
        let watched = manager.settings.clipboardExtensions.map { $0.lowercased() }
        guard !ext.isEmpty, watched.contains(ext) else { return }
        lastURL = text
        manager.presentAddDialog(url: text)
    }
}
