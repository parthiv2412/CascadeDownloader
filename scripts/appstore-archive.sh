#!/usr/bin/env bash
# Builds the sandboxed Mac App Store edition and uploads it to App Store Connect.
#
#   TEAM_ID=ABCDE12345 scripts/appstore-archive.sh            archive + upload
#   TEAM_ID=ABCDE12345 scripts/appstore-archive.sh --no-upload archive + export a .pkg only
#
# Needs: a paid Apple Developer Program membership, Xcode signed in to that account
# (Xcode → Settings → Accounts), and the app record created in App Store Connect.
# See docs/APP_STORE.md.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${TEAM_ID:?Set TEAM_ID to your 10-character Apple team ID (developer.apple.com/account → Membership).}"
UPLOAD=1
[ "${1:-}" = "--no-upload" ] && UPLOAD=0

scripts/bootstrap.sh

if [ ! -x vendor/ffmpeg/bin/ffmpeg ]; then
  echo "==> Building the bundled LGPL FFmpeg (needed by the App Store build, ~10 min once)"
  for tool in nasm pkg-config; do command -v "$tool" >/dev/null || brew install "$tool"; done
  scripts/build-ffmpeg.sh
fi

# Archive into Xcode's own Archives folder (internal disk, shows in Organizer). Building on an
# exFAT/FAT drive would otherwise leave every file mode 0700/0600, which App Store Connect
# rejects ("files that are only readable by the root user").
STAMP="$(date +%Y-%m-%d)"
OUTDIR="${ARCHIVE_DIR:-$HOME/Library/Developer/Xcode/Archives/$STAMP}"
mkdir -p "$OUTDIR" build/AppStore
ARCHIVE="$OUTDIR/Cascade Downloader $(date +%H.%M.%S).xcarchive"
EXPORT="$OUTDIR/Cascade Downloader export"
rm -rf "$EXPORT"

echo "==> Archiving (configuration AppStore)"
xcodebuild -project CascadeDownloader.xcodeproj -scheme CascadeDownloader \
  -configuration AppStore -archivePath "$ARCHIVE" \
  -destination "generic/platform=macOS" \
  DEVELOPMENT_TEAM="$TEAM_ID" -allowProvisioningUpdates \
  -quiet archive

# Everything in the app must be readable by everyone (modes aren't part of the signature).
chmod -R u+rwX,go+rX-w "$ARCHIVE/Products/Applications"
UNREADABLE=$(find "$ARCHIVE/Products/Applications" ! -perm -o+r | wc -l | tr -d ' ')
if [ "$UNREADABLE" != 0 ]; then
  echo "error: $UNREADABLE files in the app are still not world-readable (is the archive on an exFAT/FAT drive?)." >&2
  exit 1
fi

DESTINATION=export
[ "$UPLOAD" = 1 ] && DESTINATION=upload
OPTIONS="build/AppStore/ExportOptions.plist"
cat > "$OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$DESTINATION</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><true/>
</dict>
</plist>
PLIST

echo "==> Exporting ($DESTINATION)"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" \
  -exportOptionsPlist "$OPTIONS" -allowProvisioningUpdates

if [ "$UPLOAD" = 1 ]; then
  echo "Uploaded. The build appears in App Store Connect → TestFlight after processing (usually 10–30 minutes)."
else
  echo "Exported to $EXPORT. Upload it with Transporter, or run again without --no-upload."
fi
