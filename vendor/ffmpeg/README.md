# Bundled FFmpeg

`scripts/build-ffmpeg.sh` builds an LGPL-only, static FFmpeg here (`vendor/ffmpeg/bin/ffmpeg`).
The Xcode build copies it into `Cascade Downloader.app/Contents/MacOS/ffmpeg`.

The binary and build folder are not committed to git (see `.gitignore`).

FFmpeg is licensed under the LGPL 2.1 or later (https://ffmpeg.org/legal.html).
LAME is licensed under the LGPL. If you distribute builds of Cascade that include this
binary, also publish the matching FFmpeg/LAME source versions (the script downloads them from
ffmpeg.org and sourceforge.net) and keep this notice.
