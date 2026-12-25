# Cascade Downloader — User Guide

Last updated: 30 November 2026

**Contents:** [What it is](#what-cascade-downloader-is) · [Requirements](#requirements) · [Install the app](#install-the-app) · [Install the browser extension](#install-the-browser-extension) · [Features and what to set up](#features-and-what-to-set-up) · [Everyday use](#everyday-use) · [Settings reference](#settings-reference) · [Troubleshooting](#troubleshooting) · [Privacy, legal and license](#privacy-legal-and-license)

## What Cascade Downloader is

Cascade Downloader is a free, open-source download manager for macOS, in the spirit of Internet Download Manager on Windows. It downloads files faster by using several connections at once, resumes after interruptions, saves videos from web pages, and can create translated subtitles for downloaded videos.

It has two parts that work together:

- **The Cascade app** for your Mac, which does the downloading, queues, scheduling and video processing.
- **A browser extension** for Chrome, Brave, Edge, Arc, Vivaldi, Opera, Firefox and Safari, which hands downloads and web videos to the app.

What it can do:

- **Accelerated downloads**: splits each file into up to 32 parts downloaded in parallel (8 by default).
- **Resume**: pause, quit, lose your connection or restart the Mac, and the download continues where it stopped.
- **Organising**: categories with their own folders, queues, a scheduler, a speed limiter and clipboard monitoring.
- **Video grabber**: a **Download video** button on web videos. It saves video files, HLS and DASH streams, and live streams, as video or audio only.
- **Page details in the file**: the page title, the video's poster and details such as release date are written into the downloaded video.
- **Subtitles**: detects the spoken language, transcribes it on your Mac, translates it into English and adds both subtitle tracks to the video.

Cascade is licensed under the GNU GPL v3.0. It isn't affiliated with Internet Download Manager or Tonec Inc.

## Requirements

You build Cascade yourself from the source code, which takes about 15 minutes the first time. You don't need a paid Apple Developer account.

| What | Needed for | Details |
| --- | --- | --- |
| Mac with macOS 14 Sonoma or later | Everything | Apple Silicon (M1 or later) strongly recommended for subtitles; Intel Macs run downloads fine |
| Xcode 15 or later | Building the app | Free from the Mac App Store, about 10 GB |
| Homebrew | Installing the build tools | Free from [brew.sh](https://brew.sh) |
| XcodeGen and Node.js | Generating the Xcode project and building the extension | Installed for you by `scripts/bootstrap.sh` |
| FFmpeg | Video streams, audio only, page details, subtitles | Built into the app by `scripts/build-ffmpeg.sh`, or `brew install ffmpeg` |
| About 2 GB free disk space | Subtitles | The speech model downloads once (about 1.6 GB) |
| A translation API key | English subtitle translation only | From Anthropic (Claude), OpenAI or Google Gemini; paid per use |

Everything except the translation key is free. Plain downloads need only Xcode and Homebrew.

## Install the app

One script builds Cascade and puts it in your Applications folder. Do the first-time setup once, then run the script.

### First-time setup

1. Install **Xcode** from the Mac App Store, open it once and accept the license.
2. Point the command-line tools at Xcode: in Terminal run `sudo xcode-select -s /Applications/Xcode.app`.
3. Install **Homebrew** by following the one-line command at [brew.sh](https://brew.sh).

### Download and install

1. In Terminal, download the code:

    ```bash
    git clone https://github.com/parthiv2412/CascadeDownloader.git
    cd CascadeDownloader
    ```

2. Build and install. Pick one:
    - `scripts/install.sh --ffmpeg` builds FFmpeg into the app as well. Best if you'll share the app or don't use Homebrew's FFmpeg. Takes about 10 minutes more, once.
    - `brew install ffmpeg` then `scripts/install.sh`. Quickest for your own Mac.
3. Wait for **Installed: /Applications/Cascade Downloader.app**. Cascade opens by itself.
4. When macOS asks whether Cascade may send notifications, click **Allow**. Cascade uses them for finished downloads and subtitles.

The first build downloads the speech-recognition package from GitHub, so it can take 5–10 minutes.

### Building in Xcode instead

Run `scripts/bootstrap.sh`, open `CascadeDownloader.xcodeproj`, choose the **CascadeDownloader** scheme and press ⌘R. This runs Cascade from Xcode's build folder, which suits development. Use `scripts/install.sh` for everyday use.

### Updating to a newer version

In the `CascadeDownloader` folder run `git pull`, then `scripts/install.sh` again. Your downloads list and settings are kept.

### Opening a copy someone else built

Apps that aren't notarized by Apple are blocked the first time they open. Right-click (or Control-click) **Cascade Downloader** in Applications, choose **Open**, then click **Open** again. Or run `xattr -dr com.apple.quarantine "/Applications/Cascade Downloader.app"`.

### Uninstalling

Quit Cascade, then move these to the Trash:

- `/Applications/Cascade Downloader.app`
- `~/Library/Application Support/Cascade Downloader` (downloads list, settings, speech model)
- `~/Library/Logs/Cascade Downloader`
- The browser extension, removed from each browser's extensions page

## Install the browser extension

Open the Cascade app once before installing the extension. At launch it connects itself to every supported browser it finds; **Settings → Browsers** shows which ones are connected. The install script already built the extension into the `Extension/dist` folder of the project.

### Chrome, Brave, Edge, Arc, Vivaldi, Opera

1. Open the browser's extensions page: `chrome://extensions`, `brave://extensions`, `edge://extensions`, or **Arc → Extensions → Manage Extensions**.
2. Turn on **Developer mode** (top right).
3. Click **Load unpacked** and choose the `Extension/dist/chromium` folder.
4. Pin Cascade to the toolbar from the puzzle-piece menu.
5. Click the Cascade toolbar button. It should say **App connected**.

Keep the folder where it is: the browser loads the extension from it. After `git pull`, click the reload arrow on the Cascade card.

### Firefox

1. Open `about:debugging`, then **This Firefox**.
2. Click **Load Temporary Add-on…** and choose `Extension/dist/firefox/manifest.json`.
3. Click the Cascade toolbar button, then **Allow on all sites**. Without this, Firefox hides videos and cookies from the extension.

A temporary add-on is removed when Firefox quits. To keep it permanently, sign it for free as an unlisted add-on at [addons.mozilla.org](https://addons.mozilla.org/developers/) and install the signed file.

### Safari

The Safari extension is built into the app, so there's nothing to load.

1. In Safari, open **Settings → Advanced** and turn on **Show features for web developers**.
2. Choose **Develop → Allow Unsigned Extensions** and enter your Mac password.
3. Open **Settings → Extensions**, turn on **Cascade Downloader**, and allow it on every website.

Safari turns off **Allow Unsigned Extensions** each time it quits, because the app isn't signed with a paid Apple Developer ID. Repeat step 2 after restarting Safari.

### What each browser can do

| Feature | Chrome-type browsers and Firefox | Safari |
| --- | --- | --- |
| Take over browser downloads automatically | Yes | No (Safari gives extensions no download access) |
| **Download with Cascade** right-click menu | Yes | Yes |
| **Download video** button and toolbar list | Yes | Yes |
| Start without the confirmation dialog | Optional (Settings → General) | Always asks |

## Features and what to set up

Most features work as soon as Cascade is installed. This table shows which ones need something set first; details for each follow.

| Feature | Works out of the box? | What to set up |
| --- | --- | --- |
| Accelerated, resumable downloads | Yes | Optional: connections per download (Settings → Connections) |
| Categories and folders | Yes | Optional: folders and file types (Settings → Categories) |
| Queues and scheduler | Main queue yes; schedules no | A schedule per queue (toolbar → Scheduler) |
| Speed limiter | Off | Turn on from the toolbar or Settings → Connections |
| Clipboard monitoring | Off | Settings → General → Clipboard |
| Browser download takeover | Yes, once the extension is installed | Optional: file types in the extension's popup |
| Video grabber | Needs FFmpeg | `brew install ffmpeg`, or install with `--ffmpeg` |
| Page details in videos | Needs FFmpeg | Optional: labels in the extension's popup |
| Subtitles in the spoken language | Needs FFmpeg | Nothing else; the speech model downloads on first use |
| English subtitle translation | No | An API key in Settings → Subtitles |

### Accelerated, resumable downloads

Cascade asks the server whether it can send parts of a file. If it can, Cascade splits the file into parts (8 by default) and downloads them on separate connections at the same time. When one part finishes early, its connection takes over half of the biggest remaining part, so every connection stays busy until the end.

Progress is saved per part. You can pause, quit Cascade, lose your connection or restart your Mac, and **Resume** carries on from where it stopped. Before resuming, Cascade checks the file hasn't changed on the server; if it has, it starts again. Servers that don't support parts get a single connection, and an interrupted download restarts from the beginning.

Failed parts are retried automatically, waiting a little longer each time (5 retries by default). Logins work because the extension passes on the browser's cookies.

Connections that get stuck are replaced, and a part that is interrupted continues from where it stopped. If a server only allows a few connections, Cascade uses fewer for that download. Video streams (HLS) work the same way.

**To set:** Settings → Connections → **Connections per download** (1–32) and **Retries per part**. Some servers limit or block more than about 8 connections. To change one download, use the **Connections** stepper in the download dialog.

### Categories and folders

Each finished file is sorted by its file extension into a category with its own folder: Video, Music, Documents, Compressed, Programs, Images. Anything else goes to the main download folder. Categories appear in the sidebar with their own lists.

**To set:**

- **Settings → General → Download folder**: the main folder (default `Downloads/Cascade`). Category folders inside it move with it.
- **Save into category folders**: turn off to put everything in the main folder.
- **Settings → Categories**: add, remove or rename categories, change their folder, file types (for example `mp4 mkv mov`) and sidebar icon (an SF Symbol name).

### Queues and scheduler

A queue is a list of downloads with a limit on how many run at once. The **Main Queue** starts downloads as soon as they're added (4 at a time). Other queues start only when you press **Start Queue** or when their schedule says so. That suits large downloads overnight.

**To set:** click **Scheduler** in the toolbar.

1. Select a queue, or click **+** to add one.
2. Set **Downloads at the same time**.
3. Turn on **Start this queue automatically**, then set **Start at**, optionally **Stop at**, and the days. No days selected means every day.
4. Under **When the queue finishes**, choose what happens next: nothing, quit Cascade, put the Mac to sleep, or shut it down. The first time you choose **Shut down Mac**, macOS asks to let Cascade control System Events; click **OK**.

To put a download in a queue, choose the queue in the download dialog, or right-click a download → **Move to Queue**. The Mac must be awake and Cascade running at the scheduled time.

### Speed limiter

Caps the total download speed so browsing and video calls stay smooth.

**To set:** the **Speed Limit** button in the toolbar has quick presets from 128 KB/s to 10 MB/s and an on/off switch. Settings → Connections → **Limit total download speed** sets an exact value in KB/s. When it's on, the status bar shows the limit in orange.

### Clipboard monitoring

When you copy a link to a file type you choose, Cascade opens the download dialog for it.

**To set:** Settings → General → **Watch the clipboard for download links**, then list the file types, separated by spaces (default `zip dmg pkg iso mp4 mkv mp3 pdf rar 7z m3u8`). You can always add a copied link with **File → Add from Clipboard** (⇧⌘V).

### Browser download takeover

In Chrome-type browsers and Firefox, when you download a file whose type is on the list, the extension pauses the browser's download and hands it to Cascade. If the Cascade app can't be reached, the browser finishes the download itself, so nothing is lost.

**To set:** in the extension's popup, **Send browser downloads to Cascade** switches this on or off. Under **File types to take over** you can edit the list and skip small files. In Cascade, Settings → General → **Show the download dialog for downloads from the browser** decides whether you confirm each one or they start right away.

### Video grabber

When a page plays a video, Cascade finds it and shows a **Download video** button over the player. Click it to see everything found on the page, with a **Video** and an **Audio** button for each. The toolbar button lists the same items and shows how many were found.

| Kind of video | What Cascade does |
| --- | --- |
| Video or audio file (MP4, WebM, MOV…) | Downloads it with multiple connections |
| HLS stream (.m3u8) | Downloads the pieces itself, several at a time, then joins them into one MP4. Resumable. |
| DASH stream (.mpd) | Saves it with FFmpeg into one MP4 |
| Live stream (HLS or DASH) | Records it until you click **Stop Recording**; the recording is playable even if interrupted |
| Audio only | Saves M4A (AAC) or MP3 |

Cascade refuses DRM-protected streams (Netflix, Prime Video, Disney+, Spotify and similar). It doesn't break copy protection. The right-click menu on a video also offers **Download with Cascade**.

**To set:** FFmpeg must be installed (Settings → Media shows which copy is used). To hide the button over videos, turn off **Show “Download video” button on videos** in the extension's popup.

### Page details saved into videos

When you download a video from a page, Cascade writes these into the finished MP4, M4A or MP3, without re-encoding:

| From the page | Saved as | Shown in players as |
| --- | --- | --- |
| Page title | title | Title |
| The player's poster image | cover art | Thumbnail / artwork |
| Release date | date | Year / Date |
| Actress, Actor | artist | Artist |
| Genre | genre | Genre |
| Maker | album | Album |
| Code | episode ID | Episode ID |
| All details and the page link | comment and description | Comments |

The poster comes from the video's `poster` or `data-poster` attribute, an image on the player, or the page's preview image, in that order. Details come from labels on the page such as “Release date: 2024-05-01”. The download dialog shows the title (you can edit it), the poster and the details found, with a switch to skip this for one video.

**To set:**

- **Settings → Media → Save the page title, poster and page details into downloaded videos** turns this on or off for all downloads.
- In the extension's popup, **Page details saved into videos** lists the labels to look for. Default: Release date, Actress, Actor, Maker, Genre, Code. Add your own, separated by commas.

### Subtitles

Cascade can create subtitles for any finished video:

1. Reads the audio and detects which language is spoken.
2. Transcribes the speech on your Mac with Whisper, using the Apple GPU and Neural Engine. The audio never leaves your Mac.
3. Removes lines Whisper invents over silence or music, collapses repeated lines and fixes timing.
4. Translates the lines into English with the AI service you choose. Only the text is sent; timings stay on your Mac.
5. Saves `video.<language>.srt` (for example `video.ja.srt`) and `video.en.srt` next to the video, and adds both to the video as subtitle tracks, with English on by default. The video isn't re-encoded.

If the video is already in English, there's no translation step. Without an API key you get only the original-language subtitles. Videos are processed one at a time, and Cascade keeps the Mac awake until each is done.

**To set:**

1. Settings → Subtitles → **Translate with**: Claude (Anthropic), OpenAI GPT or Google Gemini.
2. Paste your API key and click **Save**. It's stored in your Mac's Keychain. Get a key at [console.anthropic.com](https://console.anthropic.com), [platform.openai.com](https://platform.openai.com) or [aistudio.google.com](https://aistudio.google.com). Translation is billed by the service, typically well under US$1 per hour of dialogue.
3. Optional: **Model** (blank uses the default), **Speech model**, and whether to merge subtitles into the video.

To use it, tick **Create subtitles when the download finishes** in the download dialog, or right-click a finished video → **Create Subtitles**. The first time, the speech model downloads (about 1.6 GB, 5–15 minutes).

## Everyday use

The window has a sidebar on the left (status filters, categories, queues), the downloads table in the middle, and a status bar at the bottom with the total speed. Select a download to see its link, any message and a bar showing each part downloading.

### Download a file

1. Do one of these:
    - Click a download link in your browser (Chrome-type browsers and Firefox take over automatically).
    - Right-click a link → **Download with Cascade**.
    - In Cascade press ⌘N (or **+** in the toolbar) and paste a link.
2. In the dialog, check the name, category, folder and queue. The top line shows the size and whether it can resume.
3. Click **Start Download**, or **Download Later** to add it paused.

To grab every file link on a page, right-click the page → **Download All Links with Cascade**. Only links whose file types are on the takeover list are added.

### Download a video from a page

1. Play the video for a few seconds, so the page loads it.
2. Move the pointer over the video and click **Download video**, or click the Cascade toolbar button.
3. Click **Video**, or **Audio** for sound only. Items marked DRM-protected can't be downloaded.
4. In the dialog, check the title and details, optionally tick **Create subtitles when the download finishes**, then click **Start Download**.

### Record a live stream

Live streams show a red **LIVE** label. Click **Record**, then **Start Recording**. When you've got what you want, select it in Cascade and click **Stop Recording** in the toolbar. The file is finished and saved.

### Pause, resume and remove

| To | Do this |
| --- | --- |
| Pause | Select and click **Pause** (⏸), or right-click → **Pause** |
| Resume | Select and click **Resume** (▶), or double-click it |
| Pause or resume everything | **Downloads → Pause All** (⌥⌘.) or **Resume All** (⌥⌘R) |
| Start over | Right-click → **Download Again** |
| Open a finished file | Double-click it, or right-click → **Open** / **Show in Finder** |
| Remove | Select and press Delete. Choose **Remove from List** or **Move Files to Trash** |
| Clear finished downloads | **Downloads → Clear Completed** |

Unfinished downloads are saved when you quit and appear as Paused next time.

### Create subtitles for a downloaded video

Right-click a finished video → **Create Subtitles**. The Status column shows each step in purple (“Transcribing Japanese 42%”). When it's done you get a notification, and a speech-bubble icon appears beside the status. Right-click → **Show Subtitle Files** shows the `.srt` files.

To see the subtitles: QuickTime Player → **View → Subtitles**; in IINA or VLC use the **Subtitles** menu. English is on by default.

### Dub a video into English

This uses the free [VoiceStudio](https://voicestudio.sh) app, which runs on your Mac. Install it and open it once before you start.

1. Right-click a finished video → **Dub into English (VoiceStudio)**. Cascade opens VoiceStudio by itself if it's closed.
2. If the video has no subtitles yet, Cascade makes the original and English ones first, using your settings.
3. The Status column shows each step. You get a notification when it's done.

The English sound is added as a second sound track and plays by default. To hear the original, choose it in QuickTime Player → **View → Languages**, or the **Audio** menu in IINA or VLC. Subtitles and picture stay as they were. Dubbing again replaces the old dub. MP4, M4V, MOV and MKV can hold the extra track; for other formats Cascade saves the English sound next to the video as `video.en-dub.m4a`.

To change the voice: Settings → Subtitles → **English dubbing (VoiceStudio)** → **Load My VoiceStudio Voices**, then pick one. One voice speaks every line, unless you choose to copy the voices in the video, which you should only do with those people's permission.

Dubbing is slow: allow roughly 5–10 seconds for each subtitle line. The voice model that comes with VoiceStudio is licensed for non-commercial use.

### Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| ⌘N | Add download |
| ⇧⌘V | Add the link on the clipboard |
| ⌥⌘R | Resume all |
| ⌥⌘. | Pause all |
| Delete | Remove selected |
| ⌘, | Settings |

## Settings reference

Open Settings with ⌘, or the gear in the toolbar. Changes apply immediately.

| Tab | Setting | Default | What it does |
| --- | --- | --- | --- |
| General | Download folder | ~/Downloads/Cascade | Main folder; category folders sit inside it |
| General | Save into category folders | On | Off puts every file in the main folder |
| General | Show the download dialog for downloads from the browser | On | Off starts browser downloads right away (not Safari) |
| General | Watch the clipboard for download links | Off | Opens the dialog when you copy a link to a listed file type |
| General | File types (clipboard) | zip dmg pkg iso mp4 mkv mp3 pdf rar 7z m3u8 | Which copied links count |
| Connections | Connections per download | 8 | 1–32 parallel connections per file |
| Connections | Retries per part | 5 | How often a failed part is retried |
| Connections | Limit total download speed | Off | Caps all downloads together |
| Connections | Maximum | — | The cap, in KB/s |
| Categories | Name, SF Symbol, File types, Folder | 6 built-in categories | Sorting rules and folders |
| Browsers | Connection status per browser | — | Shows which browsers can talk to Cascade |
| Browsers | Reinstall Browser Connections | — | Use after moving the app or installing a new browser |
| Media | FFmpeg in use / Custom path | Bundled, then Homebrew | Which FFmpeg Cascade runs |
| Media | Save the page title, poster and page details into downloaded videos | On | Writes page details into finished files |
| Subtitles | Speech model | Large v3 Turbo | Turbo is balanced; compressed is most accurate; Small is fastest |
| Subtitles | Translate subtitles into English | On | Off makes only original-language subtitles |
| Subtitles | Translate with | Claude (Anthropic) | Or OpenAI GPT, Google Gemini |
| Subtitles | Model | claude-sonnet-5-5 / gpt-5 / gemini-2.5-flash | Change only if the service renames its models |
| Subtitles | API key | — | Saved in the Keychain; **Remove** deletes it |
| Subtitles | Voice (English dubbing) | VoiceStudio's included voice | Any voice saved in VoiceStudio |
| Subtitles | Merge subtitles into the video as tracks | On | Off keeps only the `.srt` files |

The toolbar has shortcuts to the most-used controls: **Scheduler** opens queues and schedules, and **Speed Limit** sets the speed cap.

### Extension settings

Click the Cascade button in the browser toolbar. The popup lists media found on the page and shows whether the app is connected.

| Setting | Default | What it does |
| --- | --- | --- |
| Send browser downloads to Cascade | On | Takes over downloads of listed file types (not in Safari) |
| Show “Download video” button on videos | On | The button over playing videos |
| File types to take over | Archives, disk images, installers, video, audio, documents | Which downloads Cascade takes |
| Skip files smaller than | 0 KB | Leaves small files to the browser |
| Page details saved into videos | Release date, Actress, Actor, Maker, Genre, Code | Page labels whose values are saved into videos |

## Troubleshooting

Most messages appear in the Status column (hover for the full text) and in the bar under the table when you select the download. For video stream problems, right-click the download → **Show FFmpeg Log**.

| Message or problem | What to do |
| --- | --- |
| Extension popup says **App not found** | Open Cascade once, then Settings → Browsers → **Reinstall Browser Connections**. Restart the browser. |
| Browser downloads aren't taken over | Check **Send browser downloads to Cascade** is on and the file type is listed. Safari can't take over downloads; use right-click → **Download with Cascade**. |
| No **Download video** button | Play the video first. Check the button is turned on in the popup. In Firefox, click **Allow on all sites** in the popup. |
| “FFmpeg wasn't found” | Run `brew install ffmpeg`, or reinstall with `scripts/install.sh --ffmpeg`. |
| “The server answered HTTP 403” | The link expired or needs a login. Start the download again from the page in your browser, so fresh cookies are sent. |
| “The server doesn't support resuming this file” | The server allows one connection only; the download restarts from the beginning after a pause. |
| “This stream is DRM-protected” | Cascade doesn't download protected content. |
| “Saved without the poster image” | The image server refused the request. The video itself is complete. |
| A page's details are missing | Add the page's exact label words in the popup under **Page details saved into videos**. |
| “No … API key, so the English translation was skipped” | Save a key in Settings → Subtitles, then right-click → **Create Subtitles Again**. |
| “The API key was rejected (HTTP 401/403)” | The key is wrong or the account has no credit. Create a new key, then save it again. |
| “Model not found (HTTP 404)” | Clear the **Model** field in Settings → Subtitles to use the default. |
| Stuck on “Downloading speech model” | Check your internet connection; it continues when you try again. |
| “No speech was recognised in this video” | The audio is silent or music only. |
| Subtitles appear slightly early or late | Shift the timing in your player (IINA: Subtitles → Delay; VLC: Track Synchronization). |
| “Dubbing needs the free VoiceStudio app” | Install VoiceStudio from [voicestudio.sh](https://voicestudio.sh), open it once, then try again. |
| Scheduled queue didn't start | The Mac must be awake and Cascade running at the start time. Closing the window keeps Cascade running; quitting doesn't. |
| Safari extension disappeared | Turn on **Develop → Allow Unsigned Extensions** again after restarting Safari. |
| macOS says the app can't be opened | Right-click the app → **Open** (see [Install the app](#install-the-app)). |
| The Xcode build fails | Run `scripts/bootstrap.sh` again, then **Product → Clean Build Folder** (⇧⌘K) in Xcode. Report the first error on GitHub. |

### Where Cascade keeps its files

| Path | What it holds |
| --- | --- |
| `~/Library/Application Support/Cascade Downloader/state.json` | Downloads list, categories, queues, settings (private to your user account) |
| `~/Library/Application Support/Cascade Downloader/models` | Speech model for subtitles |
| `~/Library/Logs/Cascade Downloader` | FFmpeg logs per download |
| Download folder, hidden `.name.cascadepart` files | Unfinished downloads; removed when complete |
| Download folder, hidden `.….cascadehls` folders | HLS pieces while a stream downloads; removed when complete |
| Keychain, service `io.github.parthiv2412.cascade.apikeys` | Translation API keys |

## Privacy, legal and license

- **Privacy**: Cascade has no account, no tracking and no analytics. Downloads go straight from the website to your Mac. For subtitles, audio is transcribed on your Mac; only the subtitle text goes to the translation service you picked, under that service's terms.
- **Cookies**: the extension passes the site's cookies to Cascade so downloads that need a login work. They're stored with the download in `state.json`, readable only by your user account. Remove a download to delete them.
- **Safety**: a website can't start a download in Cascade by itself. Requests that don't come from Cascade's own browser connection, including all from Safari, always show the confirmation dialog.
- **Legal**: Cascade is a general-purpose download tool. It doesn't remove DRM or other copy protection. Respect copyright and each site's terms of service; some sites forbid downloading.
- **Cost**: Cascade is free. Translation is billed by the AI service you choose, typically well under US$1 per hour of dialogue.
- **License**: Cascade is released under the GNU General Public License v3.0. The bundled FFmpeg is built LGPL-only and LAME is LGPL; their notices are in `vendor/ffmpeg/README.md`. Speech recognition uses WhisperKit by Argmax (MIT).

Source code, issues and updates: [github.com/parthiv2412/CascadeDownloader](https://github.com/parthiv2412/CascadeDownloader).
