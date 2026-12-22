#!/bin/bash
# build_app.sh — 构建 DuoCast.app（macOS 控制台 GUI + 内置 duocast-sender / duocast-receiver）
set -e
cd "$(dirname "$0")"
GUI_DIR="$(pwd)"
ROOT="$(cd "$GUI_DIR/../.." && pwd)"     # .../DuoCast工程
APP="$(cd "$ROOT/.." && pwd)/DuoCast.app"  # 最终客户端与工程同级：Mac端/DuoCast.app
SENDER="$ROOT/macos/duocast-sender"
RECEIVER="$ROOT/macos/duocast-receiver"

if [ ! -x "$SENDER" ]; then
  echo "找不到 $SENDER，先运行 ../build_sender.sh"
  exit 1
fi
if [ ! -x "$RECEIVER" ]; then
  echo "找不到 $RECEIVER，先运行 ../build_receiver.sh"
  exit 1
fi

echo "[1/4] 编译 SwiftUI 主程序（arm64 + x86_64 通用二进制）..."
SDK="$(xcrun --sdk macosx --show-sdk-path)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/duocast-app-build.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

build_gui_slice() {
  local arch="$1"
  xcrun --sdk macosx swiftc -O -parse-as-library \
    -target "${arch}-apple-macos14.0" -sdk "$SDK" \
    -framework SwiftUI -framework AppKit -framework Metal -framework CoreGraphics -framework SystemConfiguration \
    -o "$TMP/DuoCast-$arch" "$GUI_DIR/DuoCastApp.swift"
}

build_gui_slice arm64
build_gui_slice x86_64
lipo -create "$TMP/DuoCast-arm64" "$TMP/DuoCast-x86_64" -output "$GUI_DIR/DuoCast"

echo "[2/4] 生成图标 ..."
if [ ! -f "$GUI_DIR/icon_1024.png" ]; then
  echo "找不到图标母版 $GUI_DIR/icon_1024.png"
  exit 1
fi
if [ ! -f "$GUI_DIR/AppIcon.icns" ] || [ "$GUI_DIR/icon_1024.png" -nt "$GUI_DIR/AppIcon.icns" ]; then
  rm -rf "$GUI_DIR/AppIcon.iconset"
  mkdir "$GUI_DIR/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$GUI_DIR/icon_1024.png" --out "$GUI_DIR/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$GUI_DIR/icon_1024.png" --out "$GUI_DIR/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$GUI_DIR/AppIcon.iconset" -o "$GUI_DIR/AppIcon.icns"
  rm -rf "$GUI_DIR/AppIcon.iconset"
fi

echo "[3/4] 组装 DuoCast.app ..."
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$GUI_DIR/DuoCast" "$APP/Contents/MacOS/DuoCast"
cp "$SENDER" "$APP/Contents/Resources/duocast-sender"
cp "$RECEIVER" "$APP/Contents/Resources/duocast-receiver"
cp "$GUI_DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$GUI_DIR/github_mark.png" "$APP/Contents/Resources/github_mark.png"
cp "$GUI_DIR/wechat_qr.jpg" "$APP/Contents/Resources/wechat_qr.jpg"
chmod +x "$APP/Contents/MacOS/DuoCast" "$APP/Contents/Resources/duocast-sender" "$APP/Contents/Resources/duocast-receiver"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>DuoCast</string>
    <key>CFBundleDisplayName</key><string>DuoCast</string>
    <key>CFBundleIdentifier</key><string>com.duocast.control</string>
    <key>CFBundleVersion</key><string>1.11.0</string>
    <key>CFBundleShortVersionString</key><string>1.11.0</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleExecutable</key><string>DuoCast</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key><string>DuoCast 需要在局域网内自动发现 Windows 电脑并建立双向投屏连接（Mac 副屏 / Windows 投屏接收）。</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
</dict>
</plist>
PLIST

echo "[4/4] 代码签名 ..."
# 用固定的本机自签名证书签名（证书由 ./setup_signing_cert.sh 一次性创建）。
# 不要用 ad-hoc（-）：ad-hoc 的 designated requirement 是 cdhash，每次重建都变，
# macOS 的屏幕录制/辅助功能授权会跟着失效（开关看着是开的，其实对不上新程序）。
IDENTITY="DuoCast Local Signer"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
  codesign --force -s "$IDENTITY" "$APP/Contents/Resources/duocast-sender" >/dev/null 2>&1
  codesign --force -s "$IDENTITY" "$APP/Contents/Resources/duocast-receiver" >/dev/null 2>&1
  codesign --force -s "$IDENTITY" "$APP" >/dev/null 2>&1
  echo "  已用固定证书「${IDENTITY}」签名（重建后 TCC 授权保持有效）"
else
  echo "  ⚠️ 未找到「$IDENTITY」证书，回退 ad-hoc：每次重建 cdhash 变化，需要重新授权。"
  echo "     请先运行 ./setup_signing_cert.sh 一次性生成固定签名证书，再重新构建。"
  codesign --force --deep -s - "$APP" >/dev/null 2>&1 || true
fi
echo "Built: $APP ($(lipo -archs "$APP/Contents/MacOS/DuoCast") GUI)"