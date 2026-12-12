import AppKit
import SwiftUI

/// The "Download File Info" dialog: confirm name, folder, category, queue and
/// connections before a download starts. Shown for new URLs, clipboard links and
/// (unless turned off in Settings) browser downloads.
struct AddDownloadView: View {
    @Environment(DownloadManager.self) private var manager
    @State private var draft: AddDraft
    @State private var nameEdited = false
    @State private var probing = false
    @State private var probe: ProbeResult?
    @State private var probeFailed = false
    private let originalID: UUID

    init(initial: AddDraft) {
        _draft = State(initialValue: initial)
        originalID = initial.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header

            Form {
                TextField("URL", text: $draft.url)
                    .onSubmit { urlChanged() }

                TextField("File name", text: Binding(
                    get: { draft.fileName },
                    set: { draft.fileName = $0; nameEdited = true }
                ))

                Picker("Category", selection: Binding(
                    get: { draft.categoryID },
                    set: { id in
                        draft.categoryID = id
                        draft.directory = manager.folder(for: manager.categories.first { $0.id == id })
                    }
                )) {
                    Text("General").tag(UUID?.none)
                    ForEach(manager.categories) { category in
                        Label(category.name, systemImage: category.symbol).tag(UUID?.some(category.id))
                    }
                }

                LabeledContent("Save to") {
                    HStack {
                        Text(abbreviated(draft.directory))
                            .lineLimit(1)
                            .truncationMode(.head)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Choose…", action: chooseFolder)
                    }
                }

                Picker("Queue", selection: Binding(
                    get: { draft.queueID ?? manager.mainQueue.id },
                    set: { draft.queueID = $0 }
                )) {
                    ForEach(manager.queues) { queue in
                        Text(queue.name).tag(queue.id)
                    }
                }

                if draft.kind == .file {
                    Stepper(value: $draft.connections, in: 1...32) {
                        LabeledContent("Connections", value: "\(draft.connections)")
                    }
                }

                // Audio extraction and page details are left out of the App Store build (guideline 5.2.3).
                if Edition.hasVideoGrabber && (draft.kind != .file || isVideoFile) {
                    Toggle("Audio only", isOn: Binding(
                        get: { draft.audioOnly },
                        set: { value in
                            draft.audioOnly = value
                            if draft.kind != .file {
                                draft.fileName = DownloadManager.mediaFileName(draft.fileName, audioOnly: value, format: draft.audioFormat)
                            }
                        }
                    ))
                    if draft.audioOnly {
                        Picker("Audio format", selection: Binding(
                            get: { draft.audioFormat },
                            set: { format in
                                draft.audioFormat = format
                                if draft.kind != .file {
                                    draft.fileName = DownloadManager.mediaFileName(draft.fileName, audioOnly: true, format: format)
                                }
                            }
                        )) {
                            Text("M4A (AAC)").tag(AudioFormat.m4a)
                            Text("MP3").tag(AudioFormat.mp3)
                        }
                        .pickerStyle(.segmented)
                    }
                }
                if (draft.kind != .file || isVideoFile) && !draft.audioOnly {
                    Section("Subtitles") {
                        Toggle("Create subtitles when the download finishes", isOn: $draft.createSubtitles)
                        if draft.createSubtitles {
                            Text(subtitleSummary)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                if Edition.hasVideoGrabber && (draft.kind != .file || isVideoFile || !draft.details.isEmpty || draft.posterURL != nil) {
                    Section("Saved into the file") {
                        Toggle("Title, poster and page details", isOn: $draft.embedMetadata)
                        if draft.embedMetadata {
                            TextField("Title", text: Binding(
                                get: { draft.videoTitle ?? "" },
                                set: { draft.videoTitle = $0 }
                            ))
                            LabeledContent("Poster") {
                                if let poster = draft.posterURL, let url = URL(string: poster) {
                                    AsyncImage(url: url) { image in
                                        image.resizable().scaledToFit()
                                    } placeholder: {
                                        Text("Found").foregroundStyle(.secondary)
                                    }
                                    .frame(height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                    .help(poster)
                                } else {
                                    Text("None found").foregroundStyle(.secondary)
                                }
                            }
                            ForEach(draft.details.keys.sorted(), id: \.self) { key in
                                LabeledContent(key) {
                                    Text(draft.details[key] ?? "")
                                        .lineLimit(2)
                                        .textSelection(.enabled)
                                }
                            }
                            if draft.details.isEmpty {
                                Text("No labelled details (release date, maker…) were found on the page.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            if draft.kind != .file && !manager.ffmpegAvailable {
                Label("FFmpeg isn't installed, so this stream can't be saved yet. See Settings → Media.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
            }

            HStack {
                Button("Cancel", role: .cancel) { close() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Download Later") {
                    manager.add(draft, startNow: false)
                    close()
                }
                Button(draft.kind == .live ? "Start Recording" : "Start Download") {
                    manager.add(draft, startNow: true)
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: 560)
        .task(id: draft.url) { await runProbe() }
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: headerSymbol)
                .font(.system(size: 30))
                .foregroundStyle(draft.kind == .live ? Color.red : Color.accentColor)
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle).font(.headline)
                Group {
                    if probing {
                        Text("Checking link…")
                    } else if let probe {
                        Text("\(Format.bytes(probe.totalBytes)) · \(probe.acceptsRanges ? "Resumable, multi-connection" : "Single connection, can't resume")")
                    } else if probeFailed {
                        Text("Couldn't reach the server — you can still try.")
                    } else if let page = draft.pageTitle, !page.isEmpty {
                        Text(page).lineLimit(1)
                    } else {
                        Text(" ")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var headerTitle: String {
        switch draft.kind {
        case .file: "Download File"
        case .hls: "Download Video Stream (HLS)"
        case .dash: "Download Video Stream (DASH)"
        case .live: "Record Live Stream"
        }
    }

    private var headerSymbol: String {
        switch draft.kind {
        case .file: "arrow.down.doc"
        case .hls, .dash: "play.rectangle"
        case .live: "dot.radiowaves.left.and.right"
        }
    }

    private var subtitleSummary: String {
        let settings = manager.settings
        var parts = ["Detects the spoken language and transcribes it on this Mac (video.<language>.srt)"]
        if settings.translateToEnglish {
            parts.append("translates it to English with \(settings.translationProvider.displayName) (video.en.srt)")
        }
        if settings.embedSubtitles { parts.append("and merges the subtitles into the video") }
        return parts.joined(separator: ", ") + "."
    }

    private var isVideoFile: Bool {
        let ext = (draft.fileName as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "webm", "mkv", "avi", "flv", "ts"].contains(ext)
    }

    private var isValid: Bool {
        guard let url = URL(string: draft.url.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return false }
        return !draft.fileName.trimmingCharacters(in: .whitespaces).isEmpty && !draft.directory.isEmpty
    }

    private func abbreviated(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    // MARK: Actions

    private func close() {
        manager.pendingDrafts.removeAll { $0.id == originalID }
    }

    private func urlChanged() {
        draft.url = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        var request = CascadeRequest(url: draft.url)
        request.referrer = draft.referrer
        request.userAgent = draft.userAgent
        request.cookies = draft.cookies
        request.pageTitle = draft.pageTitle
        request.pageURL = draft.pageURL
        let fresh = manager.makeDraft(from: request)
        draft.kind = fresh.kind
        if !nameEdited {
            draft.fileName = fresh.fileName
            draft.categoryID = fresh.categoryID
            draft.directory = fresh.directory
        }
    }

    private func runProbe() async {
        probe = nil
        probeFailed = false
        guard draft.kind == .file, isValid else { return }
        // Wait until the user stops typing in the URL field.
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        probing = true
        let result = await manager.probe(draft)
        probing = false
        guard !Task.isCancelled else { return }
        probe = result
        probeFailed = result == nil
        if let result, !nameEdited, result.suggestedFileName != draft.fileName {
            draft.fileName = result.suggestedFileName
            let category = manager.categorize(result.suggestedFileName)
            draft.categoryID = category?.id
            draft.directory = manager.folder(for: category)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: draft.directory)
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            FolderAccess.remember(url)
            draft.directory = url.path
        }
    }
}
