#!/usr/bin/env bash
# Builds the full edition (every feature, Chrome/Firefox/Safari), signs it with your
# Developer ID, notarizes it with Apple and packs it as a zip for GitHub Releases.
#
#   TEAM_ID=ABCDE12345 scripts/notarize.sh
#
# One-time setup (see docs/APP_STORE.md):
#   1. Create a "Developer ID Application" certificate (Xcode → Settings → Accounts → Manage Certificates).
#   2. Save notary credentials in your keychain:
#        xcrun notarytool store-credentials cascade-notary --apple-id you@example.com --team-id ABCDE12345
#      (use an app-specific password from account.apple.com)
set -euo pipefail
cd "$(dirname "$0")/.."

: "${TEAM_ID:?Set TEAM_ID to your 10-character Apple team ID.}"
PROFILE="${NOTARY_PROFILE:-cascade-notary}"

scripts/bootstrap.sh
if [ ! -x vendor/ffmpeg/bin/ffmpeg ]; then
  for tool in nasm pkg-config; do command -v "$tool" >/dev/null || brew install "$tool"; done
  scripts/build-ffmpeg.sh
fi

ARCHIVE="build/DeveloperID/Cascade Downloader.xcarchive"
EXPORT="build/DeveloperID/export"
rm -rf "$ARCHIVE" "$EXPORT"

echo "==> Archiving (Release, Developer ID, hardened runtime)"
xcodebuild -project CascadeDownloader.xcodeproj -scheme CascadeDownloader \
  -configuration Release -archivePath "$ARCHIVE" \
  -destination "generic/platform=macOS" \
  DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="Developer ID Application" ENABLE_HARDENED_RUNTIME=YES \
  OTHER_CODE_SIGN_FLAGS="--timestamp" \
  -quiet archive

OPTIONS="build/DeveloperID/ExportOptions.plist"
cat > "$OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
</dict>
</plist>
PLIST
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" -exportOptionsPlist "$OPTIONS"

APP="$EXPORT/Cascade Downloader.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
ZIP="build/DeveloperID/Cascade-Downloader-$VERSION.zip"

echo "==> Notarizing (a few minutes)"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$APP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

spctl --assess --type execute --verbose "$APP"
echo
echo "Done: $ZIP"
echo "Upload it to a GitHub Release. It opens without warnings, and its Safari extension"
echo "works without Develop → Allow Unsigned Extensions."
