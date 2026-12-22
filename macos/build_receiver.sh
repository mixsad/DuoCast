#!/bin/bash
# build_receiver.sh — 构建 Mac 接收端 duocast-receiver（Windows → Mac 投屏）
set -e
cd "$(dirname "$0")"
clang++ -O2 -fobjc-arc -std=c++17 \
  -framework Cocoa -framework QuartzCore -framework AVFoundation \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
  -framework CoreGraphics -framework ApplicationServices \
  -o duocast-receiver duocast-receiver.mm
echo "Built: $(pwd)/duocast-receiver"