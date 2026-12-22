#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
sdk="$PWD/.build/sdk"
dir="$PWD/.build/throughput"
mkdir -p "$dir"
clang -O3 -std=gnu11 -I"$sdk/include/freerdp3" -I"$sdk/include/winpr3" -c mac/Bridge.c -o "$dir/Bridge.o"
swiftc -O -swift-version 5 -import-objc-header mac/Bridge.h mac/{Desktop,Session,LocalPasswords}.swift tests/render/main.swift "$dir/Bridge.o" -L"$sdk/lib" -lfreerdp-client3 -lfreerdp3 -lwinpr3 -Xlinker -rpath -Xlinker "$sdk/lib" -o "$dir/render-test"
"$dir/render-test" "$@"
