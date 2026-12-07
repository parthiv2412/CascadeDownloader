# Shipping Cascade: Mac App Store and notarized releases

Cascade ships in two editions built from the same code:

| | **Cascade Lite** (Mac App Store) | **Cascade** (full, GitHub Releases) |
| --- | --- | --- |
| Build | configuration `AppStore`, flag `APPSTORE` | configuration `Release` |
| Script | `scripts/appstore-archive.sh` | `scripts/notarize.sh` |
| Signing | Apple Distribution, App Sandbox | Developer ID, hardened runtime, notarized |
| Accelerated, resumable downloads, categories, queues, scheduler, speed limit, clipboard | Yes | Yes |
| Safari extension (links, Download All Links) | Yes, signed, no "Allow Unsigned Extensions" | Yes, signed, no "Allow Unsigned Extensions" |
| Chrome, Brave, Edge, Arc, Vivaldi, Opera, Firefox | No (native messaging needs files in the browsers' folders, which the sandbox forbids) | Yes |
| Video grabber, HLS/DASH, live recording, page details | No (App Review guideline 5.2.3) | Yes |
| Subtitles for finished videos | Yes | Yes |
| Sleep / shut down after a queue | No (sandbox) | Yes |
| FFmpeg | Bundled only | Bundled, or Homebrew |

Both use the bundle ID `io.github.parthiv2412.CascadeDownloader`, so one Apple ID record covers both.

## What changed in the code for the App Store

- `App/Support/AppStoreSupport.swift`: `Edition` flags, `FolderAccess` (security-scoped bookmarks so the sandboxed app keeps access to folders the user picks), `AIConsent` (asks before subtitle text goes to Claude, GPT or Gemini, as guideline 5.1.2(i) requires; applies to both editions).
- `App/AppStore.entitlements`: sandbox, outgoing network, user-selected folders, ~/Downloads, bookmarks. No Apple Events.
- `App/FFmpeg-AppStore.entitlements`: the bundled ffmpeg inherits the app's sandbox.
- `App/PrivacyInfo.xcprivacy`: privacy manifest (no tracking, no data collected, UserDefaults reason CA92.1).
- `project.yml`: `AppStore` configuration; build scripts skip `cascade-nmh` in it, sign ffmpeg properly for Developer ID and App Store builds, and build the Safari extension without the video grabber; `ITSAppUsesNonExemptEncryption = NO`.
- `Extension/build.mjs`: new `safari-appstore` variant (no media detection, no page hook, no Download video button).
- Settings: the Browsers tab explains Safari setup in the App Store build; Media settings hide the grabber; Scheduler hides sleep and shut down.

## Step by step

### 1. Apple Developer Program (once, about 1–2 days)
1. Enrol at [developer.apple.com/programs](https://developer.apple.com/programs/) as an individual. US$99 a year.
2. Find your Team ID under Account → Membership details.
3. In Xcode → Settings → Accounts, add your Apple ID and download certificates.

### 2. Register the app (once)
1. [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/identifiers/list) → Identifiers → + → App IDs → App: `io.github.parthiv2412.CascadeDownloader`. Add a second one for `io.github.parthiv2412.CascadeDownloader.SafariExtension`. (Xcode can also create them on the first archive.)
2. [App Store Connect](https://appstoreconnect.apple.com) → Apps → + → New App: platform macOS, name (see Listing), language English (U.S.), bundle ID above, SKU `cascade-lite`.

### 3. Build and upload the App Store edition
```sh
git pull
TEAM_ID=YOURTEAMID scripts/appstore-archive.sh
```
The first run builds FFmpeg (about 10 minutes). Then test the build before submitting:
1. In App Store Connect → TestFlight, add yourself as an internal tester and install from the TestFlight app on your Mac.
2. Check: add a download to ~/Downloads; choose another folder in Settings → General and download there; quit and relaunch and resume a paused download; enable the Safari extension and use Download with Cascade; create subtitles for a local video and confirm the permission prompt appears before translation.

### 4. Fill in the listing and submit
Copy the texts below into App Store Connect (open the test link in the review notes first to confirm it still downloads), add screenshots, then Add for Review → Submit. Review usually takes 1–3 days.

### 5. Full edition for GitHub (optional, same account)
1. Xcode → Settings → Accounts → Manage Certificates → + → Developer ID Application.
2. Create an app-specific password at [account.apple.com](https://account.apple.com), then:
   `xcrun notarytool store-credentials cascade-notary --apple-id YOUR_APPLE_ID --team-id YOURTEAMID`
3. `TEAM_ID=YOURTEAMID scripts/notarize.sh` and upload the zip from `build/DeveloperID/` to a GitHub Release.

## Listing (App Store Connect)

- **Name** (30 max): `Cascade Downloader` — if taken, `Cascade Download Manager`
- **Subtitle** (30 max): `Fast, resumable downloads`
- **Category**: Utilities; secondary Productivity
- **Price**: Free
- **Promotional text** (170 max): `Download big files faster with up to 32 connections, pick up where you left off after any interruption, and send links straight from Safari.`
- **Keywords** (100 max): `download manager,accelerator,resume,queue,scheduler,safari extension,subtitles,speed limit,batch`
- **Support URL**: `https://github.com/parthiv2412/CascadeDownloader/issues`
- **Privacy Policy URL**: `https://github.com/parthiv2412/CascadeDownloader/blob/main/PRIVACY.md`
- **Copyright**: `2026 Parthiv Patel`

**Description**

> Cascade is a download manager for your Mac. It splits each file into parts and downloads them over several connections at once, so large files finish faster, and it resumes after you pause, lose your connection or restart your Mac.
>
> FASTER DOWNLOADS
> • Up to 32 connections per file (8 by default); idle connections help with the largest remaining part
> • Automatic retries, and a check that the file hasn't changed before resuming
>
> ORGANISED
> • Categories with their own folders for video, music, documents, archives, programs and images
> • Queues with a scheduler: start large downloads overnight and quit Cascade when they finish
> • A speed limiter that keeps browsing and calls smooth
> • Clipboard monitoring for the file types you choose
>
> SAFARI EXTENSION
> • Right-click any link and choose Download with Cascade
> • Download All Links on a page in one go
>
> SUBTITLES FOR YOUR VIDEOS
> • Transcribes the speech in a finished video on your Mac with Whisper; audio never leaves your Mac
> • Optional English translation with Claude, GPT or Gemini using your own API key, only after you allow it
>
> PRIVATE
> No account, no tracking, no analytics. Downloads go straight from the website to your Mac.
>
> Cascade is open source under the GNU GPL v3.0.

**Screenshots**: Mac, 16:10, 2880×1800 (or 1440×900), 1–10. Suggested: main window with downloads running and per-part bars; add-download dialog; Scheduler; Safari right-click menu; Settings → Categories; subtitles finished.

**App Privacy** (nutrition label): Data Not Collected. Subtitle text goes to the AI service directly with the user's own key; the developer receives nothing.

**Age rating**: answer None to every content question; No to messaging, user-generated content and advertising. "Unrestricted web access": No (Cascade doesn't display web pages). If App Review disagrees, answer Yes, which makes it 18+.

**Export compliance**: already answered in Info.plist (`ITSAppUsesNonExemptEncryption = NO`, HTTPS only).

**App Review notes** (paste into Review Information → Notes):

> Cascade Lite is a general-purpose download manager. It downloads files from links the user provides (pasted, copied, or sent from the included Safari extension's "Download with Cascade" menu). It has no feature for saving audio or video streams from websites, and it refuses HLS and DASH stream links.
>
> To test: open Cascade, press Command-N, paste https://proof.ovh.net/files/100Mb.dat and click Start Download. Pause and resume it. To test the Safari extension, enable "Cascade Downloader" in Safari Settings → Extensions, then right-click any link and choose Download with Cascade.
>
> Subtitles (right-click a finished video → Create Subtitles) run speech recognition on the Mac. The first use downloads the Whisper speech model (Core ML weights, data only, no executable code) from Hugging Face into the app's container. English translation is optional, uses the user's own API key for Anthropic, OpenAI or Google, and asks for permission before any text is sent.
>
> No account or sign-in is needed.

## Review risks and how they are handled

| Risk | Guideline | Handling |
| --- | --- | --- |
| Saving video from websites | 5.2.3 | Grabber, stream and live recording left out of Lite; HLS/DASH links refused |
| App not sandboxed | 2.4.5(i) | Sandbox with minimal entitlements; folders kept through bookmarks |
| Writing into browsers' folders | 2.4.5(ii) | Native messaging installer disabled in Lite |
| Sending data to third-party AI | 5.1.2(i) | One-time consent prompt per service, before saving a key and before translating |
| Downloading the speech model | 2.4.5(iv) | Model weights are data, not code; explained in review notes |
| GPL v3 and App Store terms | Legal | You hold the copyright, so you can publish it. Before merging outside contributions, ask contributors to agree to App Store distribution (for example a line in CONTRIBUTING.md) |
| LGPL FFmpeg and LAME | Legal | Shipped as a separate executable with its notices and source build script, which LGPL allows |

## Not compiled yet

These changes were written without a Mac and have not been built. Run `scripts/bootstrap.sh` and build both configurations once in Xcode before archiving.
