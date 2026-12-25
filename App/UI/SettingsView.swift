import AppKit
import SafariServices
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            ConnectionSettings().tabItem { Label("Connections", systemImage: "network") }
            CategorySettings().tabItem { Label("Categories", systemImage: "folder") }
            BrowserSettings().tabItem { Label("Browsers", systemImage: "globe") }
            MediaSettings().tabItem { Label("Media", systemImage: "film") }
            SubtitleSettings().tabItem { Label("Subtitles", systemImage: "captions.bubble") }
        }
        .frame(width: 600, height: 500)
    }
}

// MARK: General

private struct GeneralSettings: View {
    @Environment(DownloadManager.self) private var manager

    var body: some View {
        @Bindable var manager = manager
        Form {
            Section("Saving") {
                LabeledContent("Download folder") {
                    HStack {
                        Text((manager.settings.baseFolder as NSString).abbreviatingWithTildeInPath)
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.head)
                        Button("Choose…") { chooseBaseFolder() }
                    }
                }
                Toggle("Save into category folders (Video, Music, Documents…)", isOn: $manager.settings.useCategoryFolders)
            }
            Section("Browser downloads") {
                Toggle("Show the download dialog for downloads from the browser", isOn: $manager.settings.showDialogForBrowserDownloads)
                Text("When off, downloads sent by the Chrome, Brave, Edge, Arc or Firefox extension start right away. Downloads from Safari always show the dialog.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Clipboard") {
                Toggle("Watch the clipboard for download links", isOn: $manager.settings.clipboardMonitoring)
                TextField("File types", text: Binding(
                    get: { manager.settings.clipboardExtensions.joined(separator: " ") },
                    set: { manager.settings.clipboardExtensions = Self.parseExtensions($0) }
                ))
                .disabled(!manager.settings.clipboardMonitoring)
                Text("Separate extensions with spaces, e.g. zip dmg mp4 pdf")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    static func parseExtensions(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == " " || $0 == "," })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased() }
            .filter { !$0.isEmpty }
    }

    private func chooseBaseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: manager.settings.baseFolder)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        FolderAccess.remember(url)
        let oldBase = manager.settings.baseFolder
        manager.settings.baseFolder = url.path
        // Move category folders that still live under the old base folder.
        for i in manager.categories.indices where manager.categories[i].folder.hasPrefix(oldBase) {
            let rest = String(manager.categories[i].folder.dropFirst(oldBase.count))
            manager.categories[i].folder = url.path + rest
        }
    }
}

// MARK: Connections

private struct ConnectionSettings: View {
    @Environment(DownloadManager.self) private var manager

    var body: some View {
        @Bindable var manager = manager
        Form {
            Section("Connections") {
                Stepper(value: $manager.settings.defaultConnections, in: 1...32) {
                    LabeledContent("Connections per download", value: "\(manager.settings.defaultConnections)")
                }
                Text("Each download is split into this many parts fetched in parallel. 8 works well; some servers limit or block more.")
                    .font(.caption).foregroundStyle(.secondary)
                Stepper(value: $manager.settings.maxRetries, in: 0...20) {
                    LabeledContent("Retries per part", value: "\(manager.settings.maxRetries)")
                }
            }
            Section("Speed limiter") {
                Toggle("Limit total download speed", isOn: $manager.settings.speedLimitEnabled)
                LabeledContent("Maximum") {
                    HStack {
                        TextField("KB/s", value: Binding(
                            get: { Int(manager.settings.globalSpeedLimit / 1024) },
                            set: { manager.settings.globalSpeedLimit = Int64(max(1, $0)) * 1024 }
                        ), format: .number)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                        Text("KB/s")
                    }
                }
                .disabled(!manager.settings.speedLimitEnabled)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Categories

private struct CategorySettings: View {
    @Environment(DownloadManager.self) private var manager
    @State private var selectedID: UUID?

    var body: some View {
        @Bindable var manager = manager
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selectedID) {
                    ForEach(manager.categories) { category in
                        Label(category.name, systemImage: category.symbol).tag(category.id)
                    }
                }
                HStack(spacing: 0) {
                    Button {
                        let base = URL(fileURLWithPath: manager.settings.baseFolder)
                        let category = DownloadCategory(name: "New Category", symbol: "folder", extensions: [],
                                                        folder: base.appendingPathComponent("New Category").path)
                        manager.categories.append(category)
                        selectedID = category.id
                    } label: { Image(systemName: "plus").frame(width: 24, height: 20) }
                    Button {
                        guard let id = selectedID else { return }
                        manager.categories.removeAll { $0.id == id }
                        for item in manager.items where item.record.categoryID == id { item.record.categoryID = nil }
                        selectedID = nil
                    } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                    .disabled(selectedID == nil)
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(6)
            }
            .frame(width: 180)

            Divider()

            if let id = selectedID, let index = manager.categories.firstIndex(where: { $0.id == id }) {
                Form {
                    TextField("Name", text: $manager.categories[index].name)
                    TextField("SF Symbol", text: $manager.categories[index].symbol)
                    TextField("File types", text: Binding(
                        get: { manager.categories[index].extensions.joined(separator: " ") },
                        set: { manager.categories[index].extensions = GeneralSettings.parseExtensions($0) }
                    ), axis: .vertical)
                    LabeledContent("Folder") {
                        HStack {
                            Text((manager.categories[index].folder as NSString).abbreviatingWithTildeInPath)
                                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                            Button("Choose…") {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = true
                                panel.canChooseFiles = false
                                panel.canCreateDirectories = true
                                if panel.runModal() == .OK, let url = panel.url {
                                    FolderAccess.remember(url)
                                    manager.categories[index].folder = url.path
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .id(id)
            } else {
                Text("Select a category").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: Browsers

private struct BrowserSettings: View {
    @State private var refresh = 0
    @State private var message: String?

    var body: some View {
        if Edition.isAppStore {
            appStoreBody
        } else {
            fullBody
        }
    }

    /// The App Store build is sandboxed and works with Safari through its built-in extension.
    private var appStoreBody: some View {
        Form {
            Section("Safari") {
                Text("Cascade’s Safari extension is installed with the app. Turn it on in Safari → Settings → Extensions, then allow it on all websites.")
                Text("Right-click a link and choose **Download with Cascade**, or right-click a page and choose **Download All Links with Cascade**.")
                Button("Open Safari Extension Settings") {
                    SFSafariApplication.showPreferencesForExtension(withIdentifier: SafariExtensionInfo.identifier) { _ in }
                }
            }
            Section("Other browsers") {
                Text("Copy a download link in any browser and press ⇧⌘V in Cascade, or turn on clipboard monitoring in Settings → General.")
            }
        }
        .font(.callout)
        .formStyle(.grouped)
    }

    private var fullBody: some View {
        Form {
            Section("Native messaging (Chrome, Brave, Edge, Arc, Vivaldi, Opera, Firefox)") {
                ForEach(NativeHostInstaller.browsers) { browser in
                    LabeledContent(browser.name) {
                        if !NativeHostInstaller.browserPresent(browser) {
                            Text("Not installed").foregroundStyle(.secondary)
                        } else if NativeHostInstaller.isInstalled(browser) {
                            Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Label("Not set up", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                        }
                    }
                }
                .id(refresh)
                HStack {
                    Button("Reinstall Browser Connections") {
                        let done = NativeHostInstaller.installAll()
                        message = done.isEmpty ? "No supported browsers found." : "Set up for \(done.joined(separator: ", "))."
                        refresh += 1
                    }
                    if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                }
                if NativeHostInstaller.hostExecutable == nil {
                    Text("cascade-nmh is missing from the app bundle. Rebuild the app in Xcode.")
                        .font(.caption).foregroundStyle(.red)
                }
            }
            Section("Installing the extension") {
                Text("**Chrome, Brave, Edge, Arc, Vivaldi:** open the extensions page, turn on Developer mode, choose “Load unpacked” and select `Extension/dist/chromium` in the project folder.")
                Text("**Firefox:** open `about:debugging` → This Firefox → “Load Temporary Add-on…” and pick `Extension/dist/firefox/manifest.json`. For a permanent install, sign it on addons.mozilla.org (free).")
                Text("**Safari:** Safari → Settings → Advanced → “Show features for web developers”, then Develop → “Allow Unsigned Extensions”, then enable Cascade in Settings → Extensions. Safari turns this off when it quits, so repeat after each restart.")
                Button("Open Safari Extension Settings") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Safari.app"))
                }
            }
            .font(.callout)
        }
        .formStyle(.grouped)
    }
}

// MARK: Media

private struct MediaSettings: View {
    @Environment(DownloadManager.self) private var manager

    var body: some View {
        @Bindable var manager = manager
        Form {
            Section("FFmpeg") {
                LabeledContent("In use") {
                    if let url = FFmpegLocator.find(override: manager.settings.ffmpegPathOverride) {
                        Text(url.path).foregroundStyle(.secondary).textSelection(.enabled)
                    } else {
                        Text("Not found").foregroundStyle(.red)
                    }
                }
                if !Edition.isAppStore {
                TextField("Custom path (optional)", text: $manager.settings.ffmpegPathOverride)
                Text("Cascade uses the FFmpeg bundled in the app (build it with scripts/build-ffmpeg.sh). Otherwise it looks for Homebrew’s (brew install ffmpeg).")
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
            if Edition.hasVideoGrabber {
            Section("Metadata") {
                Toggle("Save the page title, poster and page details into downloaded videos", isOn: $manager.settings.embedMetadata)
                Text("Details come from labels on the page (Release date, Actress, Actor, Maker, Genre, Code by default). Change the labels in the browser extension’s popup → “Page details saved into videos”.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("What the video grabber can save") {
                Text("• Video files that pages load directly (MP4, WebM, MOV…)\n• HLS (.m3u8) and DASH (.mpd) streams, merged into one MP4\n• Live HLS/DASH streams, recorded until you press Stop\n• Audio only, as M4A or MP3")
                Text("DRM-protected streams (Netflix, Prime Video, Disney+, Spotify and similar) are refused. Check each site’s terms before downloading.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Subtitles

private struct SubtitleSettings: View {
    @Environment(DownloadManager.self) private var manager
    @State private var keyText = ""
    @State private var keyStatus: String?
    @State private var refresh = 0

    var body: some View {
        @Bindable var manager = manager
        let provider = manager.settings.translationProvider
        Form {
            Section("Speech recognition (runs on this Mac)") {
                Picker("Speech model", selection: $manager.settings.whisperModel) {
                    ForEach(WhisperModelChoice.allCases) { Text($0.label).tag($0) }
                }
                Text("The model downloads once the first time you create subtitles (Large v3 Turbo is about 1.6 GB) and is kept in ~/Library/Application Support/Cascade Downloader/models. The spoken language is detected automatically.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Verbatim transcripts (no censoring)", isOn: $manager.settings.verbatimTranscripts)
                Text("Writes every word exactly as spoken, including swearing and explicit language, fillers and repeated sounds, and keeps quiet or whispered lines. Turn off for tidier subtitles.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Words to help recognition", text: $manager.settings.speechPrompt,
                          prompt: Text("Names, slang or spellings, e.g. Parthiv, Ahmedabad"))
                Text("Optional. Whisper uses these to spell names and unusual words the way you write them.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("English translation") {
                Toggle("Translate subtitles into English", isOn: $manager.settings.translateToEnglish)
                Picker("Translate with", selection: $manager.settings.translationProvider) {
                    ForEach(TranslationProvider.allCases) { Text($0.displayName).tag($0) }
                }
                if provider != .whisper {
                    TextField("Model", text: Binding(
                        get: { manager.settings.translationModels[provider.rawValue] ?? "" },
                        set: { manager.settings.translationModels[provider.rawValue] = $0 }
                    ), prompt: Text(provider.defaultModel))
                }
                if provider.isLocal {
                    Text(provider == .whisper
                         ? "Translates the speech straight to English on this Mac. No API key, no internet, nothing filtered. Uses the original Large v3 model (downloads once, about 950 MB); wording is more literal than an AI chat model."
                         : "Uses a model running in Ollama on this Mac. No API key and nothing leaves the computer. Install Ollama from ollama.com, then in Terminal run: ollama pull \(provider.defaultModel)")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    LabeledContent("API key") {
                        HStack {
                            SecureField("API key", text: $keyText,
                                        prompt: Text(APIKeys.key(for: provider) == nil ? "Paste API key" : "•••••• saved"))
                                .labelsHidden()
                            Button("Save") {
                                guard AIConsent.ensure(provider) else {
                                    keyStatus = "Not saved. Translation needs your permission to send subtitle text to \(provider.displayName)."
                                    return
                                }
                                keyStatus = APIKeys.save(keyText, for: provider) ? "Saved to your Keychain." : "Couldn't save the key."
                                keyText = ""
                                refresh += 1
                            }
                            .disabled(keyText.trimmingCharacters(in: .whitespaces).isEmpty)
                            if APIKeys.key(for: provider) != nil {
                                Button("Remove") {
                                    APIKeys.remove(provider)
                                    AIConsent.revoke(provider)
                                    keyStatus = "Removed."
                                    refresh += 1
                                }
                            }
                        }
                        .id(refresh)
                    }
                    Text(keyStatus ?? "Stored in your Mac's Keychain. Get a key at \(provider.keyHint). Without a key, only the original-language subtitles are made.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            #if !APPSTORE
            DubbingSettings()
            #endif

            Section("Output") {
                Toggle("Merge subtitles into the video as tracks", isOn: $manager.settings.embedSubtitles)
                Text("After every subtitle job, the new subtitles replace any subtitle tracks already in the video. English is turned on by default; the original language is a second track. Switch tracks in QuickTime (View → Subtitles), IINA or VLC. The .srt files are always kept next to the video.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

#if !APPSTORE
/// Settings → Subtitles → English dubbing.
private struct DubbingSettings: View {
    @Environment(DownloadManager.self) private var manager
    @State private var voices: [VoiceStudio.Voice] = []
    @State private var status: String?
    @State private var loading = false

    var body: some View {
        let settings = manager.settings
        Section("English dubbing (VoiceStudio)") {
            Picker("Voice", selection: Binding(
                get: { manager.settings.dubVoice },
                set: { id in
                    if id == VoiceStudio.copySpeakers, !DubConsent.ensure() { return }
                    manager.settings.dubVoice = id
                    manager.settings.dubVoiceName = voices.first { $0.id == id }?.name ?? ""
                }
            )) {
                Text("VoiceStudio's included voice").tag("")
                ForEach(voices.filter { $0.id != VoiceStudio.includedVoice }) { Text($0.name).tag($0.id) }
                Text("Copy the voices in the video (needs their permission)").tag(VoiceStudio.copySpeakers)
                if !settings.dubVoice.isEmpty, settings.dubVoice != VoiceStudio.copySpeakers, !voices.contains(where: { $0.id == settings.dubVoice }) {
                    Text(settings.dubVoiceName.isEmpty ? "Saved voice" : settings.dubVoiceName).tag(settings.dubVoice)
                }
            }
            HStack {
                Button("Load My VoiceStudio Voices") { load(open: true) }.disabled(loading)
                if loading { ProgressView().controlSize(.small) }
                if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
            }
            Text("Right-click a finished video → Dub into English. The free VoiceStudio app speaks the English subtitles on this Mac, keeps the music and background sounds, and adds the result as a second sound track; the original stays in the video. One voice speaks every line unless you choose to copy the voices in the video.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { load(open: false) }
    }

    /// - Parameter open: start VoiceStudio if it's closed (only when the button is clicked).
    private func load(open: Bool) {
        loading = open
        Task { @MainActor in
            defer { loading = false }
            do {
                if open {
                    status = "Starting VoiceStudio…"
                    try await VoiceStudio.start()
                } else {
                    guard await VoiceStudio.isReady() else { return }
                }
                voices = try await VoiceStudio.voices()
                status = open ? (voices.isEmpty ? "No saved voices yet. Make one in VoiceStudio." : "\(voices.count) voice\(voices.count == 1 ? "" : "s") found.") : nil
            } catch {
                status = error.localizedDescription
            }
        }
    }
}
#endif
