#!/bin/bash
set -eu
cd "$(dirname "$0")"
sdk=$PWD/.build/sdk
clang -O3 -std=gnu11 -I"$sdk/include/freerdp3" -I"$sdk/include/winpr3" "$@" -c mac/Bridge.c -o .build/Bridge.o
