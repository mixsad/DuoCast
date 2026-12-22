#!/bin/bash
# 编译 DuoCast macOS 发送端（通用二进制：Apple Silicon arm64 + Intel x86_64）
set -e
cd "$(dirname "$0")"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/duocast-sender-build.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

build_slice() {
  local arch="$1"
  xcrun --sdk macosx clang -O2 -fobjc-arc -Wall -Wno-unused-function \
    -arch "$arch" -mmacosx-version-min=14.0 -isysroot "$SDK" \
    -framework Foundation -framework CoreGraphics -framework CoreVideo \
    -framework CoreMedia -framework VideoToolbox -framework ScreenCaptureKit \
    -framework ApplicationServices \
    -o "$TMP/duocast-sender-$arch" duocast_sender.m
}

build_slice arm64
build_slice x86_64
lipo -create "$TMP/duocast-sender-arm64" "$TMP/duocast-sender-x86_64" -output duocast-sender
chmod +x duocast-sender
echo "Built: $(pwd)/duocast-sender ($(lipo -archs duocast-sender))"
