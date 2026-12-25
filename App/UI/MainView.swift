import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SidebarItem: Hashable {
    case all, active, unfinished, completed
    case category(UUID)
    case queue(UUID)
}

struct MainView: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.openWindow) private var openWindow
    @State private var sidebar: SidebarItem? = .all
    @State private var selection: Set<UUID> = []
    @State private var showingQueues = false
    @State private var confirmDelete: [DownloadItem] = []

    var body: some View {
        NavigationSplitView {
            SidebarView(selection: $sidebar)
                .navigationSplitViewColumnWidth(min: 180, ideal: 210)
        } detail: {
            VStack(spacing: 0) {
                DownloadTable(items: filteredItems, selection: $selection,
                              onDelete: { confirmDelete = $0 })
                if let item = singleSelection {
                    Divider()
                    DetailBar(item: item)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { StatusBar() }
        }
        .navigationTitle(title)
        .toolbar { toolbar }
        .sheet(item: pendingDraftBinding) { draft in
            AddDownloadView(initial: draft)
                .environment(manager)
                // New identity per draft: with several pending (Download All Links), SwiftUI
                // would otherwise keep the first draft's @State and show the same file again.
                .id(draft.id)
        }
        .sheet(isPresented: $showingQueues) {
            QueuesView().environment(manager)
        }
        .confirmationDialog(
            confirmDelete.count == 1 ? "Remove “\(confirmDelete[0].record.fileName)”?" : "Remove \(confirmDelete.count) downloads?",
            isPresented: Binding(get: { !confirmDelete.isEmpty }, set: { if !$0 { confirmDelete = [] } })
        ) {
            Button("Remove from List") { removeConfirmed(deleteFiles: false) }
            Button("Move Files to Trash", role: .destructive) { removeConfirmed(deleteFiles: true) }
            Button("Cancel", role: .cancel) { confirmDelete = [] }
        } message: {
            Text("Unfinished parts are always deleted.")
        }
        .onAppear {
            if let delegate = NSApp.delegate as? AppDelegate {
                delegate.openMainWindow = { [openWindow] in openWindow(id: "main") }
            }
        }
    }

    // MARK: Derived state

    private var pendingDraftBinding: Binding<AddDraft?> {
        // The dialog removes its draft when it closes; the setter is intentionally a no-op.
        Binding(get: { manager.pendingDrafts.first }, set: { _ in })
    }

    private var filteredItems: [DownloadItem] {
        switch sidebar ?? .all {
        case .all: manager.items
        case .active: manager.items.filter { $0.record.status.isActive || $0.record.status == .queued }
        case .unfinished: manager.items.filter { $0.record.status != .completed }
        case .completed: manager.items.filter { $0.record.status == .completed }
        case .category(let id): manager.items.filter { $0.record.categoryID == id }
        case .queue(let id): manager.items.filter { ($0.record.queueID ?? manager.mainQueue.id) == id }
        }
    }

    private var selectedItems: [DownloadItem] {
        manager.items.filter { selection.contains($0.id) }
    }

    private var singleSelection: DownloadItem? {
        selectedItems.count == 1 ? selectedItems[0] : nil
    }

    private var selectedQueue: DownloadQueue? {
        if case .queue(let id) = sidebar { return manager.queues.first { $0.id == id } }
        return nil
    }

    private var title: String {
        switch sidebar ?? .all {
        case .all: "All Downloads"
        case .active: "Active"
        case .unfinished: "Unfinished"
        case .completed: "Completed"
        case .category(let id): manager.categories.first { $0.id == id }?.name ?? "Category"
        case .queue(let id): manager.queues.first { $0.id == id }?.name ?? "Queue"
        }
    }

    private func removeConfirmed(deleteFiles: Bool) {
        for item in confirmDelete { manager.remove(item, deleteFile: deleteFiles) }
        selection.subtract(confirmDelete.map(\.id))
        confirmDelete = []
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { manager.presentAddDialog() } label: {
                Label("Add URL", systemImage: "plus")
            }
            .help("Add a download (⌘N)")

            Button {
                selectedItems.forEach { manager.resume($0) }
            } label: { Label("Resume", systemImage: "play.fill") }
            .disabled(!selectedItems.contains { $0.record.status.canResume })
            .help("Resume")

            Button {
                selectedItems.forEach { manager.pause($0) }
            } label: {
                Label(selectedItems.contains { $0.record.status == .recording } ? "Stop Recording" : "Pause",
                      systemImage: selectedItems.contains { $0.record.status == .recording } ? "stop.fill" : "pause.fill")
            }
            .disabled(!selectedItems.contains { $0.record.status.isActive || $0.record.status == .queued })
            .help("Pause (live streams: stop recording and save)")

            Button {
                confirmDelete = selectedItems
            } label: { Label("Remove", systemImage: "trash") }
            .disabled(selectedItems.isEmpty)
            .help("Remove")
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if let queue = selectedQueue, !queue.isMain {
                if manager.isRunning(queue) {
                    Button { manager.stopQueue(queue) } label: { Label("Stop Queue", systemImage: "stop.circle") }
                } else {
                    Button { manager.startQueue(queue) } label: { Label("Start Queue", systemImage: "play.circle") }
                }
            }

            Button { showingQueues = true } label: { Label("Scheduler", systemImage: "calendar.badge.clock") }
                .help("Queues and scheduler")

            SpeedLimitMenu()

            SettingsLink { Label("Settings", systemImage: "gearshape") }
                .help("Settings")
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(DownloadManager.self) private var manager
    @Binding var selection: SidebarItem?

    var body: some View {
        List(selection: $selection) {
            Section("Downloads") {
                row("All", "tray.full", .all, count: manager.items.count)
                row("Active", "arrow.down.circle", .active,
                    count: manager.items.filter { $0.record.status.isActive || $0.record.status == .queued }.count)
                row("Unfinished", "clock.arrow.circlepath", .unfinished,
                    count: manager.items.filter { $0.record.status != .completed }.count)
                row("Completed", "checkmark.circle", .completed,
                    count: manager.items.filter { $0.record.status == .completed }.count)
            }
            Section("Categories") {
                ForEach(manager.categories) { category in
                    row(category.name, category.symbol, .category(category.id),
                        count: manager.items.filter { $0.record.categoryID == category.id }.count)
                }
            }
            Section("Queues") {
                ForEach(manager.queues) { queue in
                    Label {
                        HStack {
                            Text(queue.name)
                            Spacer()
                            if manager.isRunning(queue) && !queue.isMain {
                                Image(systemName: "play.fill").font(.caption2).foregroundStyle(.green)
                            }
                            if queue.schedule.enabled {
                                Image(systemName: "clock").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    } icon: {
                        Image(systemName: queue.isMain ? "list.bullet" : "list.bullet.indent")
                    }
                    .tag(SidebarItem.queue(queue.id))
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ title: String, _ symbol: String, _ tag: SidebarItem, count: Int) -> some View {
        Label(title, systemImage: symbol)
            .badge(count)
            .tag(tag)
    }
}

// MARK: - Download table

struct DownloadTable: View {
    @Environment(DownloadManager.self) private var manager
    let items: [DownloadItem]
    @Binding var selection: Set<UUID>
    let onDelete: ([DownloadItem]) -> Void

    var body: some View {
        Table(items, selection: $selection) {
            TableColumn("Name") { item in
                HStack(spacing: 6) {
                    Image(nsImage: icon(for: item.record))
                        .resizable()
                        .frame(width: 18, height: 18)
                    Text(item.record.fileName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.record.kind != .file {
                        Text(item.record.kind == .live ? "LIVE" : item.record.kind.rawValue.uppercased())
                            .font(.caption2.bold())
                            .padding(.horizontal, 4)
                            .background(item.record.kind == .live ? Color.red.opacity(0.85) : Color.accentColor.opacity(0.7),
                                        in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(.white)
                    }
                }
            }
            .width(min: 220, ideal: 340)

            TableColumn("Size") { item in
                Text(sizeText(item)).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 90)

            TableColumn("Progress") { item in
                ProgressCell(item: item)
            }
            .width(min: 120, ideal: 170)

            TableColumn("Speed") { item in
                Text(Format.speed(item.speed)).monospacedDigit()
            }
            .width(min: 70, ideal: 90)

            TableColumn("Time Left") { item in
                Text(item.record.status == .recording ? Format.duration(item.recordedSeconds) : Format.duration(item.eta))
                    .monospacedDigit()
            }
            .width(min: 60, ideal: 75)

            TableColumn("Status") { item in
                StatusCell(item: item)
            }
            .width(min: 80, ideal: 110)

            TableColumn("Added") { item in
                Text(item.record.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 130)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            contextMenu(for: manager.items.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            for item in manager.items where ids.contains(item.id) {
                if item.record.status == .completed {
                    NSWorkspace.shared.open(item.record.fileURL)
                } else if item.record.status.canResume {
                    manager.resume(item)
                }
            }
        }
        .onDeleteCommand { onDelete(manager.items.filter { selection.contains($0.id) }) }
    }

    @ViewBuilder
    private func contextMenu(for items: [DownloadItem]) -> some View {
        if items.count == 1, let item = items.first, item.record.status == .completed {
            Button("Open") { NSWorkspace.shared.open(item.record.fileURL) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.record.fileURL]) }
            Divider()
        }
        let subtitleCandidates = items.filter { SubtitleService.canTranscribe($0.record) }
        if !subtitleCandidates.isEmpty {
            let busy = subtitleCandidates.filter { manager.subtitles.isQueuedOrRunning($0.id) }
            if busy.isEmpty {
                Button(subtitleCandidates.contains { $0.record.subtitleFiles != nil } ? "Create Subtitles Again" : "Create Subtitles") {
                    subtitleCandidates.forEach { manager.createSubtitles($0) }
                }
                let englishCandidates = subtitleCandidates.filter { SubtitleService.sourceSubtitles(for: $0.record) != nil }
                if !englishCandidates.isEmpty {
                    Button("Regenerate English Subtitles Only") {
                        englishCandidates.forEach { manager.createEnglishSubtitles($0) }
                    }
                }
                let mergeCandidates = subtitleCandidates.filter { !SubtitleService.subtitleTracks(for: $0.record).isEmpty }
                if !mergeCandidates.isEmpty {
                    Button("Merge Subtitles into Video (Replace Old)") {
                        mergeCandidates.forEach { manager.mergeSubtitles($0) }
                    }
                }
                #if !APPSTORE
                let dubCandidates = subtitleCandidates.filter { $0.record.subtitleLanguage != "en" }
                if !dubCandidates.isEmpty {
                    Button(dubCandidates.contains { $0.record.dubbed == true } ? "Dub into English Again" : "Dub into English (VoiceStudio)") {
                        dubCandidates.forEach { manager.dubIntoEnglish($0) }
                    }
                }
                #endif
            } else {
                Button(Edition.isAppStore ? "Cancel Subtitles" : "Cancel Subtitles or Dub") { busy.forEach { manager.cancelSubtitles($0) } }
            }
            if items.count == 1, let item = items.first, let files = item.record.subtitleFiles, !files.isEmpty {
                Button("Show Subtitle Files") {
                    let dir = URL(fileURLWithPath: item.record.directory)
                    NSWorkspace.shared.activateFileViewerSelecting(files.map { dir.appendingPathComponent($0) })
                }
            }
            Divider()
        }
        if items.contains(where: { $0.record.status.canResume }) {
            Button("Resume") { items.forEach { manager.resume($0) } }
        }
        if items.contains(where: { $0.record.status.isActive || $0.record.status == .queued }) {
            Button("Pause") { items.forEach { manager.pause($0) } }
        }
        Button("Download Again") { items.forEach { manager.redownload($0) } }
        Menu("Move to Queue") {
            ForEach(manager.queues) { queue in
                Button(queue.name) {
                    for item in items { item.record.queueID = queue.id }
                    manager.markDirty()
                    manager.scheduleQueues()
                }
            }
        }
        Divider()
        Button("Copy Link") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(items.map(\.record.url).joined(separator: "\n"), forType: .string)
        }
        if items.count == 1, let page = items.first?.record.pageURL, let url = URL(string: page) {
            Button("Open Source Page") { NSWorkspace.shared.open(url) }
        }
        if items.count == 1, let item = items.first,
           FileManager.default.fileExists(atPath: DownloadManager.ffmpegLogURL(for: item.id).path) {
            Button("Show FFmpeg Log") { NSWorkspace.shared.open(DownloadManager.ffmpegLogURL(for: item.id)) }
        }
        Divider()
        Button("Remove…", role: .destructive) { onDelete(items) }
    }

    private func sizeText(_ item: DownloadItem) -> String {
        if item.record.kind == .live || (item.record.kind != .file && item.record.status != .completed) {
            return Format.bytes(item.record.receivedBytes)
        }
        return Format.bytes(item.record.totalBytes)
    }

    private func icon(for record: DownloadRecord) -> NSImage {
        let ext = (record.fileName as NSString).pathExtension
        if let type = UTType(filenameExtension: ext.isEmpty ? "data" : ext) {
            return NSWorkspace.shared.icon(for: type)
        }
        return NSWorkspace.shared.icon(for: .data)
    }
}

struct ProgressCell: View {
    let item: DownloadItem

    var body: some View {
        HStack(spacing: 6) {
            if item.subtitleStage != nil {
                if let progress = item.subtitleProgress {
                    ProgressView(value: progress).tint(.purple)
                    Text(Format.percent(progress)).font(.caption).monospacedDigit().frame(width: 46, alignment: .trailing)
                } else {
                    ProgressView().progressViewStyle(.linear).tint(.purple)
                }
            } else if item.record.status == .recording {
                Image(systemName: "record.circle").foregroundStyle(.red)
                Text("Recording").font(.caption)
            } else if item.record.status == .completed {
                ProgressView(value: 1).tint(.green)
            } else if let progress = item.progress {
                ProgressView(value: progress)
                Text(Format.percent(progress)).font(.caption).monospacedDigit().frame(width: 46, alignment: .trailing)
            } else if item.record.status.isActive {
                ProgressView().progressViewStyle(.linear)
            }
        }
    }
}

struct StatusCell: View {
    let item: DownloadItem

    var body: some View {
        HStack(spacing: 4) {
            if let stage = item.subtitleStage {
                Image(systemName: "captions.bubble").foregroundStyle(.purple)
                Text(stage).lineLimit(1)
            } else {
                Text(item.record.status.label)
                if item.record.status == .downloading && item.activeConnections > 1 {
                    Text("×\(item.activeConnections)").font(.caption).foregroundStyle(.secondary)
                }
                if item.record.status == .completed, let language = item.record.subtitleLanguage {
                    Image(systemName: "captions.bubble.fill").foregroundStyle(.secondary)
                        .help("Subtitles: \(Languages.name(language))\(language == "en" ? "" : " + English")")
                }
            }
        }
        .foregroundStyle(item.record.status == .failed ? Color.red : Color.primary)
        .help(item.record.errorMessage ?? item.record.status.label)
    }
}

// MARK: - Detail bar (segments, like IDM's connection view)

struct DetailBar: View {
    @Environment(DownloadManager.self) private var manager
    let item: DownloadItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.record.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                if let error = item.record.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }
            if item.record.kind == .file, let total = item.record.totalBytes, total > 0, !item.record.segments.isEmpty {
                SegmentBar(segments: item.record.segments, total: total)
                    .frame(height: 10)
                Text("\(item.record.segments.count) segments · \(item.activeConnections) connections · \(Format.bytes(item.record.receivedBytes)) of \(Format.bytes(total))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

struct SegmentBar: View {
    let segments: [Segment]
    let total: Int64

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(.secondary.opacity(0.2)))
            for segment in segments where segment.received > 0 {
                let x = size.width * CGFloat(segment.start) / CGFloat(total)
                let w = max(1, size.width * CGFloat(segment.received) / CGFloat(total))
                context.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)), with: .color(.accentColor))
            }
            // Mark segment boundaries.
            for segment in segments {
                let x = size.width * CGFloat(segment.start) / CGFloat(total)
                context.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(.primary.opacity(0.25)))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

// MARK: - Status bar and speed limiter

struct StatusBar: View {
    @Environment(DownloadManager.self) private var manager

    var body: some View {
        HStack(spacing: 14) {
            let active = manager.items.filter { $0.record.status.isActive }.count
            Label("\(active) active", systemImage: "arrow.down.circle")
            Label(Format.speed(manager.totalSpeed).isEmpty ? "0 KB/s" : Format.speed(manager.totalSpeed),
                  systemImage: "speedometer")
            if manager.settings.speedLimitEnabled {
                Label("Limited to \(Format.speed(Double(manager.settings.globalSpeedLimit)))", systemImage: "tortoise")
                    .foregroundStyle(.orange)
            }
            Spacer()
            if !manager.ffmpegAvailable {
                Label("FFmpeg not found — video streams disabled", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
    }
}

struct SpeedLimitMenu: View {
    @Environment(DownloadManager.self) private var manager
    private let presets: [Int64] = [128, 256, 512, 1024, 2048, 5120, 10240].map { $0 * 1024 }

    var body: some View {
        Menu {
            Button(manager.settings.speedLimitEnabled ? "Turn Off Speed Limit" : "Turn On Speed Limit") {
                manager.settings.speedLimitEnabled.toggle()
            }
            Divider()
            ForEach(presets, id: \.self) { value in
                Button {
                    manager.settings.globalSpeedLimit = value
                    manager.settings.speedLimitEnabled = true
                } label: {
                    if manager.settings.speedLimitEnabled && manager.settings.globalSpeedLimit == value {
                        Label(Format.speed(Double(value)), systemImage: "checkmark")
                    } else {
                        Text(Format.speed(Double(value)))
                    }
                }
            }
        } label: {
            Label("Speed Limit", systemImage: manager.settings.speedLimitEnabled ? "tortoise.fill" : "hare")
        }
        .help("Speed limiter")
    }
}
