#!/bin/bash
# build_receiver.sh — 构建 Mac 接收端 duocast-receiver（Windows → Mac 投屏，通用二进制：arm64 + x86_64）
set -e
cd "$(dirname "$0")"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/duocast-receiver-build.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

build_slice() {
  local arch="$1"
  xcrun --sdk macosx clang++ -O2 -fobjc-arc -std=c++17 \
    -arch "$arch" -mmacosx-version-min=14.0 -isysroot "$SDK" \
    -framework Cocoa -framework Metal -framework QuartzCore -framework AVFoundation \
    -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
    -framework CoreGraphics -framework ApplicationServices \
    -o "$TMP/duocast-receiver-$arch" duocast-receiver.mm
}

build_slice arm64
build_slice x86_64
lipo -create "$TMP/duocast-receiver-arm64" "$TMP/duocast-receiver-x86_64" -output duocast-receiver
chmod +x duocast-receiver
echo "Built: $(pwd)/duocast-receiver ($(lipo -archs duocast-receiver))"
