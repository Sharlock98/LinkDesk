#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
core=$PWD/.build/game
lib=$PWD/${OUTPUT_DIR:-dist/game}/LinkDesk.app/Contents/Frameworks
test -e "$lib/libopus.0.dylib" || { echo 'Run ./build.sh --game first'; exit 1; }
./compile.sh
./game/engine.sh
sources=()
for f in mac/*.swift; do [ "$f" = mac/main.swift ] || sources+=("$f"); done
swiftc -O -D LINKDESK_GAME_MONITOR -parse-as-library -swift-version 5 -D LINKDESK_GAME -import-objc-header game/LinkDesk.h \
    -Xcc -I/opt/homebrew/opt/libssh/include -Xcc -I"$core/src/src" \
    "${sources[@]}" game/*.swift tests/game/Window.swift .build/Bridge.o \
    "$core/libgame.a" "$core/lib/libmoonlight-common-c.a" "$core/lib/enet/libenet.a" \
    "$lib/libssh.4.dylib" "$lib/libopus.0.dylib" "$lib/libcrypto.3.dylib" \
    "$lib"/lib{freerdp-client3,freerdp3,winpr3}.3.dylib -lexpat -framework AudioToolbox -framework AudioUnit \
    -framework CoreMedia -framework VideoToolbox -Xlinker -rpath -Xlinker "$lib" -o "$core/game-window"
if [ "${1:-}" != --build-only ]; then "$core/game-window" "$@"; fi
