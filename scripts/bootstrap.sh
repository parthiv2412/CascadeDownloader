#!/usr/bin/env bash
# One-time setup: installs the tools, builds the browser extensions and generates
# the Xcode project. Safe to run again any time (e.g. after editing project.yml).
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v brew >/dev/null; then
  echo "Homebrew is required: https://brew.sh" >&2
  exit 1
fi

for tool in xcodegen node; do
  if ! command -v "$tool" >/dev/null; then
    echo "==> Installing $tool"
    brew install "$tool"
  fi
done

echo "==> Building browser extensions"
node Extension/build.mjs

echo "==> Generating CascadeDownloader.xcodeproj"
xcodegen generate

if [ ! -x vendor/ffmpeg/bin/ffmpeg ]; then
  echo
  echo "Note: no bundled FFmpeg yet. Video streams need it. Either:"
  echo "  scripts/build-ffmpeg.sh      (LGPL build that ships inside the app, ~10 min)"
  echo "  brew install ffmpeg          (quick, for your own Mac only)"
fi

echo
echo "Done. Open CascadeDownloader.xcodeproj, pick the CascadeDownloader scheme and press ⌘R."
