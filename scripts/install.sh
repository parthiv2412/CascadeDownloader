#!/usr/bin/env bash
# Builds Cascade Downloader in Release mode and installs it in /Applications.
#
#   scripts/install.sh              build + install (uses an existing FFmpeg if there is one)
#   scripts/install.sh --ffmpeg     also build the bundled LGPL FFmpeg first (~10 min, once)
#
# Needs Xcode (from the App Store) and Homebrew (https://brew.sh).
set -euo pipefail
cd "$(dirname "$0")/.."

if ! xcode-select -p 2>/dev/null | grep -q "Xcode.app"; then
  echo "Xcode is required. Install it from the App Store, open it once, then run:" >&2
  echo "  sudo xcode-select -s /Applications/Xcode.app" >&2
  exit 1
fi

scripts/bootstrap.sh

if [ "${1:-}" = "--ffmpeg" ]; then
  for tool in nasm pkg-config; do command -v "$tool" >/dev/null || brew install "$tool"; done
  scripts/build-ffmpeg.sh
fi

echo "==> Building Cascade Downloader (Release)"
xcodebuild -project CascadeDownloader.xcodeproj -scheme CascadeDownloader \
  -configuration Release -derivedDataPath build -quiet build

APP="build/Build/Products/Release/Cascade Downloader.app"
[ -d "$APP" ] || { echo "Build finished but $APP wasn't found." >&2; exit 1; }

echo "==> Installing to /Applications"
osascript -e 'quit app "Cascade Downloader"' >/dev/null 2>&1 || true
rm -rf "/Applications/Cascade Downloader.app"
ditto "$APP" "/Applications/Cascade Downloader.app"

# Opening it once registers the browser connection with the app's new location.
open "/Applications/Cascade Downloader.app"

echo
echo "Installed: /Applications/Cascade Downloader.app"
if [ ! -x vendor/ffmpeg/bin/ffmpeg ] && ! command -v ffmpeg >/dev/null; then
  echo "Note: no FFmpeg found. Video streams need it: run 'brew install ffmpeg' or 'scripts/install.sh --ffmpeg'."
fi
echo "Next: install the browser extension from Extension/dist (see readmore.md)."
