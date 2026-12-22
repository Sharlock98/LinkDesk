#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
core=$PWD/.build/game
lib=$PWD/${OUTPUT_DIR:-dist/game}/LinkDesk.app/Contents/Frameworks
./compile.sh
./game/engine.sh
swiftc -O -parse-as-library -swift-version 5 -import-objc-header game/LinkDesk.h \
    -Xcc -I/opt/homebrew/opt/libssh/include -Xcc -I"$core/src/src" \
    mac/{Desktop,Session,LocalPasswords}.swift game/{GameHost,GameClient,GamePacing,GameRenderer,GameStream,GameInput,GameScreen}.swift \
    tests/game/Live.swift .build/Bridge.o "$core/libgame.a" "$core/lib/libmoonlight-common-c.a" "$core/lib/enet/libenet.a" \
    "$lib"/lib{opus.0,crypto.3,freerdp-client3.3,freerdp3.3,winpr3.3}.dylib \
    -lexpat -framework AudioToolbox -framework AudioUnit -framework CoreMedia -framework VideoToolbox \
    -Xlinker -rpath -Xlinker "$lib" -o "$core/live"
if [ "${1:-}" != --build-only ]; then "$core/live" "$@"; fi
