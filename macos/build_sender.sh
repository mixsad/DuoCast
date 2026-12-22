#!/bin/bash
# 编译 DuoCast macOS 发送端
set -e
cd "$(dirname "$0")"
clang -O2 -fobjc-arc -Wall -Wno-unused-function \
  -framework Foundation -framework CoreGraphics -framework CoreVideo \
  -framework CoreMedia -framework VideoToolbox -framework ScreenCaptureKit \
  -framework ApplicationServices \
  -o duocast-sender duocast_sender.m
echo "Built: $(pwd)/duocast-sender"