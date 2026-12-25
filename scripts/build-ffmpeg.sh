#!/usr/bin/env bash
# Builds a static, LGPL-only FFmpeg for Cascade Downloader and puts it at
# vendor/ffmpeg/bin/ffmpeg, where the Xcode build copies it into the app.
#
# - No --enable-gpl / --enable-nonfree, so the binary stays LGPL-2.1+.
# - HTTPS uses Apple's Secure Transport (no OpenSSL needed).
# - MP3 encoding uses LAME (LGPL), built statically here.
# - DASH streams (.mpd) are read with the libxml2 that comes with macOS.
# - Builds for the Mac you run it on (arm64 on Apple silicon). Set ARCH=x86_64 to override.
#
# Requirements: Xcode command line tools, and `brew install nasm pkg-config` (nasm only
# matters for x86_64).
#
# Usage: scripts/build-ffmpeg.sh

set -euo pipefail

FFMPEG_VERSION="${FFMPEG_VERSION:-7.1.1}"
LAME_VERSION="3.100"
ARCH="${ARCH:-$(uname -m)}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${WORK:-$ROOT/vendor/ffmpeg/build}"
PREFIX="$WORK/prefix"
OUT="$ROOT/vendor/ffmpeg/bin"
JOBS="$(sysctl -n hw.ncpu)"

mkdir -p "$WORK" "$PREFIX" "$OUT"
cd "$WORK"

export MACOSX_DEPLOYMENT_TARGET=14.0
export CFLAGS="-arch $ARCH -mmacosx-version-min=14.0 -O2"
export LDFLAGS="-arch $ARCH -mmacosx-version-min=14.0"

echo "==> LAME $LAME_VERSION"
if [ ! -f "$PREFIX/lib/libmp3lame.a" ]; then
  curl -L --fail -o lame.tar.gz "https://downloads.sourceforge.net/project/lame/lame/$LAME_VERSION/lame-$LAME_VERSION.tar.gz"
  tar xzf lame.tar.gz
  pushd "lame-$LAME_VERSION" >/dev/null
  # LAME 3.100's symbol list mentions a function that no longer exists.
  sed -i '' '/lame_init_old/d' include/libmp3lame.sym
  HOST_FLAG=()
  if [ "$ARCH" != "$(uname -m)" ]; then
    [ "$ARCH" = "arm64" ] && HOST_FLAG=(--host=aarch64-apple-darwin) || HOST_FLAG=(--host="$ARCH-apple-darwin")
  fi
  ./configure --prefix="$PREFIX" --disable-shared --enable-static --disable-frontend "${HOST_FLAG[@]+"${HOST_FLAG[@]}"}"
  make -j"$JOBS"
  make install
  popd >/dev/null
fi

echo "==> FFmpeg $FFMPEG_VERSION"
if [ ! -d "ffmpeg-$FFMPEG_VERSION" ]; then
  curl -L --fail -o ffmpeg.tar.xz "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz"
  tar xf ffmpeg.tar.xz
fi
# FFmpeg finds libxml2 (needed for DASH) through pkg-config; describe the macOS copy to it.
SDK="$(xcrun --sdk macosx --show-sdk-path)"
XML_VERSION="$(sed -n 's/.*LIBXML_DOTTED_VERSION "\(.*\)".*/\1/p' "$SDK/usr/include/libxml2/libxml/xmlversion.h")"
mkdir -p "$PREFIX/lib/pkgconfig"
cat > "$PREFIX/lib/pkgconfig/libxml-2.0.pc" <<PC
Name: libXML
Description: libxml2 from the macOS SDK
Version: $XML_VERSION
Libs: -lxml2
Cflags: -I$SDK/usr/include/libxml2
PC
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig"

pushd "ffmpeg-$FFMPEG_VERSION" >/dev/null
make distclean >/dev/null 2>&1 || true
./configure \
  --prefix="$PREFIX" \
  --arch="$ARCH" \
  --cc=clang \
  --extra-cflags="$CFLAGS -I$PREFIX/include" \
  --extra-ldflags="$LDFLAGS -L$PREFIX/lib" \
  --pkg-config-flags=--static \
  --enable-static --disable-shared \
  --disable-ffplay --disable-ffprobe --disable-doc --disable-debug \
  --enable-securetransport \
  --enable-videotoolbox --enable-audiotoolbox \
  --enable-libmp3lame \
  --enable-libxml2 --enable-demuxer=dash \
  --disable-sdl2 --disable-xlib --disable-libxcb
make -j"$JOBS"
cp ffmpeg "$OUT/ffmpeg"
popd >/dev/null

strip "$OUT/ffmpeg" || true
echo
echo "Done: $OUT/ffmpeg"
"$OUT/ffmpeg" -hide_banner -version | head -n 3
echo
echo "Check the license line says LGPL:"
"$OUT/ffmpeg" -hide_banner -L | head -n 2
