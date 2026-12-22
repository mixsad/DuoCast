#!/bin/bash
# package_release.sh — 把构建好的 Universal DuoCast.app 拆成独立的 Apple Silicon / Intel 发布包
#
# 用法:
#   ./package_release.sh [输出目录]
# 输入:
#   gui/build_app.sh 生成的同级文件 ../DuoCast.app（可用 DUOCAST_APP 覆盖路径）
# 输出（默认 macos/release/）:
#   DuoCast-v<版本>-macOS-AppleSilicon.zip  （解压后为 DuoCast.app，arm64 单架构）
#   DuoCast-v<版本>-macOS-Intel.zip         （解压后为 DuoCast.app，x86_64 单架构）
#   AppleSilicon/DuoCast.app、Intel/DuoCast.app（精简后的 app，供本地归档）
set -euo pipefail
cd "$(dirname "$0")"

SRC_APP="${DUOCAST_APP:-$(cd ../.. && pwd)/DuoCast.app}"
OUT_DIR="${1:-$(pwd)/release}"
mkdir -p "$OUT_DIR"

if [ ! -d "$SRC_APP" ]; then
  echo "找不到 ${SRC_APP}，请先在 macos/gui 运行 ./build_app.sh"
  exit 1
fi

VER="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$SRC_APP/Contents/Info.plist")"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/duocast-split-release.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

package_variant() {
  local arch="$1" label="$2"
  local work="$TMP/$label"
  mkdir -p "$work"
  ditto "$SRC_APP" "$work/DuoCast.app"
  local app="$work/DuoCast.app"

  for rel in "Contents/MacOS/DuoCast" "Contents/Resources/duocast-sender" "Contents/Resources/duocast-receiver"; do
    local bin="$app/$rel"
    lipo -thin "$arch" "$bin" -output "$TMP/thin-${label}.bin"
    mv "$TMP/thin-${label}.bin" "$bin"
    chmod +x "$bin"
    local got
    got="$(lipo -archs "$bin")"
    if [ "$got" != "$arch" ]; then
      echo "❌ $rel 架构异常: $got（期望 $arch）"
      exit 1
    fi
  done

  local IDENTITY="DuoCast Local Signer"
  if security find-identity -v -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
    codesign --force -s "$IDENTITY" "$app/Contents/Resources/duocast-sender" >/dev/null 2>&1
    codesign --force -s "$IDENTITY" "$app/Contents/Resources/duocast-receiver" >/dev/null 2>&1
    codesign --force -s "$IDENTITY" "$app" >/dev/null 2>&1
  else
    codesign --force --deep -s - "$app" >/dev/null 2>&1 || true
  fi
  codesign --verify --deep --strict "$app"

  rm -rf "$OUT_DIR/$label"
  mkdir -p "$OUT_DIR/$label"
  ditto "$app" "$OUT_DIR/$label/DuoCast.app"

  local zip="$OUT_DIR/DuoCast-v${VER}-macOS-${label}.zip"
  rm -f "$zip"
  (cd "$work" && ditto -c -k --keepParent --norsrc --noextattr "DuoCast.app" "$zip")
  echo "Built: $zip ($(stat -f %z "$zip") bytes, $label/$arch)"
}

echo "Packaging DuoCast $VER from Universal staging app..."
package_variant arm64 AppleSilicon
package_variant x86_64 Intel
echo "Done. Output: $OUT_DIR"
