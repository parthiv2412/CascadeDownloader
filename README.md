# Cascade Downloader

A free, open-source download manager for macOS, in the spirit of Internet Download Manager:
multi-connection accelerated downloads, resume after interruptions, queues with a scheduler,
and browser extensions with a video grabber for Chrome, Brave, Edge, Arc, Vivaldi, Firefox and Safari.

Native Swift/SwiftUI · macOS 14 Sonoma or later · GPL-3.0

New here? Read the **[User Guide (readmore.md)](readmore.md)**: installation, browser extensions, every feature, settings and troubleshooting.

## Features

**Downloads**
- Splits each file into up to 32 parts downloaded in parallel (8 by default), each on its own connection.
- Dynamic segmentation: when a part finishes, its connection takes over half of the largest remaining part, so all connections stay busy until the end.
- Resume after pause, network loss, sleep, crash or reboot. Progress is saved per part, and the file is checked against the server's ETag, Last-Modified and size before resuming.
- Automatic retries with backoff, and a fallback to a single connection when a server ignores range requests.
- Sends the browser's cookies, referrer and user agent, so links that need a login still work.

**Organising**
- Categories (Video, Music, Documents, Compressed, Programs, Images) with their own folders and file types. You can edit them.
- Queues, each with its own number of simultaneous downloads.
- Scheduler: start and stop a queue at set times on chosen days. When a queue finishes, Cascade can quit, put the Mac to sleep, or shut it down.
- Speed limiter, for all downloads together or for one download.
- Clipboard monitoring: offers to download links to file types you choose when you copy them.

**Video grabber** (needs FFmpeg, see below)
- Detects video and audio that pages load: direct files, HLS (`.m3u8`) and DASH (`.mpd`) streams.
- Shows a **Download video** button over playing videos, and a list of everything found on the page.
- Merges streams into a single MP4. Live streams are recorded until you press Stop.
- Audio only, saved as M4A or MP3.
- DRM-protected streams (FairPlay, Widevine, PlayReady) are detected and refused.

**Subtitles**
- Detects the spoken language and transcribes it on your Mac with Whisper (WhisperKit, Apple GPU and Neural Engine), then cleans the result up.
- Translates the subtitles into English with Claude, GPT or Gemini, using your own API key (Settings → Subtitles; stored in the Keychain).
- Saves `video.<language>.srt` and `video.en.srt` next to the video, and adds both to the video as subtitle tracks you can switch on and off, with English on by default. The video isn't re-encoded.
- Turn it on in the download dialog, or right-click a finished video and choose **Create Subtitles**. The speech model (about 1.6 GB) downloads once into `~/Library/Application Support/Cascade Downloader/models`.

**English dubbing** (needs the free [VoiceStudio](https://voicestudio.sh) app)
- Right-click a finished video and choose **Dub into English**. VoiceStudio speaks the English subtitles on your Mac, over the original music and background sounds.
- The dub is added as a second sound track, on by default. The original sound stays in the video, which isn't re-encoded.
- Not in the App Store edition.

## Project layout

```
App/              macOS app (SwiftUI)
  Engine/         download engine, queues, persistence
  Media/          FFmpeg runner, stream inspection
  Support/        scheduler, clipboard, notifications, browser host installer
  Subtitles/      speech-to-text, translation, subtitle tracks, dubbing
  UI/             windows and settings
NativeHost/       cascade-nmh: the native messaging host browsers launch
SafariExtension/  Safari web extension handler (bundled inside the app)
Shared/           code used by the app, host and Safari extension
Extension/        one browser extension source → Chromium, Firefox and Safari builds
scripts/          install.sh, bootstrap.sh, build-ffmpeg.sh
project.yml       XcodeGen project definition
```

## Install

**Full instructions, every feature and every setting: [readmore.md](readmore.md).**

You need macOS 14 or later, Xcode 15 or later and [Homebrew](https://brew.sh). Then:

```bash
git clone https://github.com/parthiv2412/CascadeDownloader.git
cd CascadeDownloader
brew install ffmpeg          # or use: scripts/install.sh --ffmpeg (bundles an LGPL FFmpeg)
scripts/install.sh           # builds the app and installs it in /Applications
```

The app is ad-hoc signed, so you don't need an Apple Developer account. For development, run `scripts/bootstrap.sh`, open `CascadeDownloader.xcodeproj`, and press ⌘R on the **CascadeDownloader** scheme. After editing `project.yml`, run `xcodegen generate` again. The `.xcodeproj` is generated and isn't committed.

## Installing the browser extensions

Open the Cascade app once first. It registers its native messaging host with every supported browser it finds (Settings → Browsers shows the status).

| Browser | How to install |
|---|---|
| Chrome, Brave, Edge, Arc, Vivaldi, Opera | Open the extensions page → turn on **Developer mode** → **Load unpacked** → select `Extension/dist/chromium`. The extension ID is always `bjolkeadalgkbmbcoihcllpgcndfklel`. |
| Firefox | `about:debugging` → **This Firefox** → **Load Temporary Add-on…** → select `Extension/dist/firefox/manifest.json`. Click the toolbar button and allow access to all sites. A temporary add-on is removed when Firefox restarts. To install it permanently, have it signed (free) as an unlisted add-on on addons.mozilla.org. |
| Safari | Built into the app. In Safari: Settings → Advanced → turn on **Show features for web developers**, then **Develop → Allow Unsigned Extensions**, then turn on Cascade in Settings → Extensions. Safari resets "Allow Unsigned Extensions" every time it quits, because the app isn't signed with a paid Apple Developer ID. |

What each browser can do:

| | Chromium / Firefox | Safari |
|---|---|---|
| Take over browser downloads automatically | ✓ | – (Safari has no downloads API for extensions) |
| "Download with Cascade" context menu | ✓ | ✓ |
| Video grabber button and popup list | ✓ | ✓ |
| Start without the confirmation dialog | optional | always asks |

## How the pieces talk

```
Browser extension ──sendNativeMessage──▶ cascade-nmh ──open -g cascade://add?d=…──▶ Cascade app
Safari extension  ──sendNativeMessage──▶ SafariWebExtensionHandler ──cascade://──▶ Cascade app
```

Requests from `cascade-nmh` carry a random token stored in
`~/Library/Application Support/Cascade Downloader/host-token`. Requests without a valid token, such as a web page opening a `cascade://` link or a download from Safari, always show the confirmation dialog, so a website can't start a download silently.

## Unsigned app on other Macs

Builds you share without notarization are blocked by Gatekeeper the first time they open. To open one, right-click the app → **Open**, or run `xattr -dr com.apple.quarantine "/Applications/Cascade Downloader.app"`.

## Legal

Cascade is a general-purpose download tool. It doesn't circumvent DRM, and some sites forbid downloading in their terms of service. Respect copyright and the terms of the sites you use.

Cascade Downloader is licensed under the GNU General Public License v3.0 (see `LICENSE`).
The bundled FFmpeg is built LGPL-only (see `vendor/ffmpeg/README.md`). Cascade isn't affiliated with Internet Download Manager or Tonec Inc.
