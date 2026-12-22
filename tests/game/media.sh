#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
core=$PWD/.build/game
mkdir -p "$core"
# Test the actual decoder with bounded 8-bit SDR fixtures, without a network or GPU capture.
for codec in h264 hevc; do
  ffmpeg -loglevel error -y -f lavfi -i color=white:s=2560x1440 -frames:v 1 \
    -c:v "${codec}_videotoolbox" -pix_fmt yuv420p -f "$codec" "$core/white.$codec"
done
clang -O2 -std=gnu11 -Igame -I"$core/src/src" tests/game/media.c game/Video.c \
  -framework CoreMedia -framework VideoToolbox -framework CoreVideo -framework CoreFoundation -o "$core/media"
"$core/media" "$core/white.h264" "$core/white.hevc"
clang -O2 -std=gnu11 -Igame -I"$core/src/src" -I/opt/homebrew/opt/opus/include \
  tests/game/audio.c /opt/homebrew/opt/opus/lib/libopus.0.dylib \
  -framework AudioUnit -framework AudioToolbox -o "$core/audio-test"
"$core/audio-test"
