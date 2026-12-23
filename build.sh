#!/bin/bash
set -eu
cd "$(dirname "$0")"
game=0
case "${1:-}" in
  --game) game=1 ;;
  "") ;;
  *) echo "Usage: ./build.sh [--game]" >&2; exit 2 ;;
esac
sdk=$PWD/.build/sdk
ssh=/opt/homebrew/opt/libssh
[ -f "$ssh/lib/libssh.4.dylib" ] || { echo "请先运行 brew install libssh" >&2; exit 1; }
[ -d "$sdk" ] || ./engine.sh
./compile.sh
out=${OUTPUT_DIR:-dist}
if [ "$game" = 1 ]; then
  out=${OUTPUT_DIR:-dist/game}
  [ -f /opt/homebrew/opt/opus/lib/libopus.0.dylib ] || { echo "请先运行 brew install opus" >&2; exit 1; }
  ./game/engine.sh
fi
app=$out/LinkDesk.app
contents=$app/Contents
lib=$contents/Frameworks
res=$contents/Resources
mkdir -p "$lib" "$res" "$contents/MacOS"
cp -L "$ssh/lib/libssh.4.dylib" "$lib/"
cp "$ssh/COPYING" "$res/libssh-COPYING.txt"
cp tools/LinkDeskPower.ps1 "$res/"
cp mac/Info.plist "$contents"
if [ -s .local-bundle-id ]; then
  plutil -replace CFBundleIdentifier -string "$(cat .local-bundle-id)" "$contents/Info.plist"
fi
cp .build/FreeRDP-3.35.0/LICENSE "$res/FreeRDP-LICENSE.txt"
cp /opt/homebrew/opt/openssl@3/LICENSE.txt "$res/OpenSSL-LICENSE.txt"
bridge=mac/AppBridge.h
extra=()
if [ "$game" = 1 ]; then
  bridge=game/LinkDesk.h
  core=$PWD/.build/game
  cp -L /opt/homebrew/opt/opus/lib/libopus.0.dylib "$lib/"
  cp /opt/homebrew/opt/opus/COPYING "$res/Opus-COPYING.txt"
  cp LICENSE "$res/LinkDesk-MIT.txt"
  cp game/NOTICE.txt "$res/GameMode-NOTICE.txt"
  cp "$core/src/LICENSE.txt" "$res/Moonlight-GPLv3.txt"
  for name in enet nanors; do cp "$core/src/$name/LICENSE" "$res/$name-LICENSE.txt"; done
  plutil -replace NSLocalNetworkUsageDescription -string "连接指定的远程桌面、SFTP 设备和 Sunshine 游戏主机。" "$contents/Info.plist"
  plutil -replace CFBundleVersion -string "23" "$contents/Info.plist"
  plutil -replace CFBundleShortVersionString -string "0.9.2" "$contents/Info.plist"
  extra=(-D LINKDESK_GAME -Xcc -I"$core/src/src" game/*.swift "$core/libgame.a"
    "$core/lib/libmoonlight-common-c.a" "$core/lib/enet/libenet.a"
    "$lib/libopus.0.dylib" "$lib/libcrypto.3.dylib" -lexpat -framework AudioToolbox
    -framework AudioUnit -framework VideoToolbox -framework CoreMedia -framework Security)
fi
for name in freerdp-client3 freerdp3 winpr3; do cp -L "$sdk/lib/lib$name.3.dylib" "$lib"; done
for name in ssl crypto; do cp -L "/opt/homebrew/opt/openssl@3/lib/lib$name.3.dylib" "$lib"; done
for file in "$lib"/*.dylib; do
  chmod u+w "$file"
  install_name_tool -id "@rpath/$(basename "$file")" "$file"
  while read -r dependency; do
    install_name_tool -change "$dependency" "@rpath/$(basename "$dependency")" "$file"
  done < <(otool -L "$file" | awk '/^.*\/opt\/homebrew\/.*lib(ssl|crypto)\.3\.dylib /{print $1}')
  codesign -f -s - "$file"
done
swiftc -O -swift-version 5 -import-objc-header "$bridge" -Xcc -I"$ssh/include" "$lib/libssh.4.dylib" \
  ${extra[@]+"${extra[@]}"} \
  mac/*.swift .build/Bridge.o -L"$sdk/lib" \
  -lfreerdp-client3 -lfreerdp3 -lwinpr3 -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' -o "$contents/MacOS/LinkDesk"
if [ -f tools/IconGenerator.swift ]; then
  swift tools/IconGenerator.swift
  iconutil --convert icns .build/LinkDesk.iconset -o "$res/LinkDesk.icns"
fi
codesign -f -s - "$app"
codesign --verify --deep --strict "$app"

if otool -L "$lib"/*.dylib "$contents/MacOS/LinkDesk" | grep -E '^[[:space:]]+/(opt|Users|usr/local)/'; then
  echo "Unbundled dependency" >&2
  exit 1
fi
ditto -c -k --keepParent "$app" "$out/LinkDesk.zip"
