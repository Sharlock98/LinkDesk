#!/bin/bash
# Build the optional, pinned Sunshine client engine in a private build tree.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD/.build/game"
mkdir -p "$root"
cd "$root"
fetch() {
  local name=$1 repo=$2 rev=$3 digest=$4
  local file=$name.tar.gz
  if ! echo "$digest  $file" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl -fsSL --retry 3 "https://codeload.github.com/$repo/tar.gz/$rev" -o "$file.part"
    echo "$digest  $file.part" | shasum -a 256 -c -
    mv "$file.part" "$file"
  fi
}
fetch moonlight-common-c moonlight-stream/moonlight-common-c ab8181cabaea5deb69d4c7d3911a04ecdfa4e114 e626a161070851f7bae6c516e9d42a1b229f35644889939cb2bc29ff74c1521f
fetch enet cgutman/enet dc2b340ad5014bdda041b331a118410569475e04 17b1fef4fd1f0d391fc44a4b88bedcf029fb0278e0f98cb8223d13f5b6f31a85
fetch nanors sleepybishop/nanors 5c1685d972b1b8c9d1d11891d13b446b38d37415 4c46258a6f737d8f648af3d3cd1a633ee5c046d1e758b7161d770d2b9480c250
stamp=$(shasum -a 256 moonlight-common-c.tar.gz enet.tar.gz nanors.tar.gz)
if [ ! -e src/.version ] || [ "$stamp" != "$(cat src/.version)" ]; then
  rm -rf src lib
  mkdir -p src/enet src/nanors
  tar xzf moonlight-common-c.tar.gz --strip-components=1 -C src
  for name in enet nanors; do tar xzf "$name.tar.gz" --strip-components=1 -C "src/$name"; done
  echo "$stamp" > src/.version
fi
cmake -G Ninja -S src -B lib -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=Release \
  -DOPENSSL_ROOT_DIR=/opt/homebrew/opt/openssl@3
cmake --build lib -j 8
cd ../..
for file in Stream Video Audio; do
  clang -O3 -std=gnu11 -Wall -Wextra -Wno-unused-parameter -I"$root/src/src" \
    -I/opt/homebrew/opt/openssl@3/include -I/opt/homebrew/opt/opus/include \
    -c "game/$file.c" -o "$root/$file.o"
done
libtool -static -o "$root/libgame.a" "$root"/{Stream,Video,Audio}.o
