#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
lib="$PWD/${OUTPUT_DIR:-dist}/LinkDesk.app/Contents/Frameworks"
if [ "${1:-}" = "--benchmark" ]; then
  swiftc -O -parse-as-library -swift-version 5 -import-objc-header mac/AppBridge.h -Xcc -I/opt/homebrew/opt/libssh/include \
    mac/{SFTP,TransferBatch,TransferMeter}.swift tests/sftp/benchmark.swift "$lib/libssh.4.dylib" -Xlinker -rpath -Xlinker "$lib" -o .build/sftp-benchmark
  ssh-agent python3 tests/sftp/server.py .build/sftp-benchmark
  echo "Proxy with ${2:-4} ms added round trip"
  ssh-agent python3 tests/sftp/server.py .build/sftp-benchmark "${2:-4}"
  exit
fi
swiftc -parse-as-library -swift-version 5 -import-objc-header mac/AppBridge.h -Xcc -I/opt/homebrew/opt/libssh/include \
  mac/{Desktop,Home,Session,LocalPasswords,Transfers,FileBrowser,TransferBatch,TransferMeter,SFTP}.swift tests/sftp/main.swift .build/Bridge.o \
  -L"$PWD/.build/sdk/lib" -lfreerdp-client3 -lfreerdp3 -lwinpr3 \
  "$lib/libssh.4.dylib" -Xlinker -rpath -Xlinker "$lib" -o .build/sftp-test
ssh-agent python3 tests/sftp/server.py .build/sftp-test
