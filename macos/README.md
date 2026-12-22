# macOS build notes / macOS 构建说明

See the [root README](../README.md) for features, downloads, and usage.
功能、下载与使用说明见[根目录 README](../README.md)。

## Requirements / 环境

- macOS 14+ (Apple Silicon recommended; HDR capture needs Apple Silicon + macOS 15+)
- Xcode Command Line Tools (`swiftc`, `clang`, `codesign`)

## Build / 构建

```bash
cd macos

./build_sender.sh          # duocast-sender  (Objective-C / ScreenCaptureKit / VideoToolbox)
./build_receiver.sh        # duocast-receiver (Objective-C++ / VideoToolbox + AVSampleBufferDisplayLayer)

cd gui
./setup_signing_cert.sh   # one-time: create and trust "DuoCast Local Signer"
./build_app.sh            # outputs ../DuoCast.app (single app bundle with GUI + kernels + icon)
```

If the local signing certificate already exists, `build_app.sh` uses it so macOS Screen Recording
and Accessibility permissions survive rebuilds. Without it, the script falls back to ad-hoc signing.

若已运行过 `setup_signing_cert.sh`，`build_app.sh` 会复用固定证书签名，系统权限在重新构建后仍然有效；
找不到证书时才会退回 ad-hoc 签名。

## Structure / 目录

| Path | Purpose |
|---|---|
| `duocast_sender.m` | Virtual display + capture + hardware encode + UDP transport |
| `duocast-receiver.mm` | Receive Windows desktop, VideoToolbox decode, display layer |
| `gui/DuoCastApp.swift` | SwiftUI console (discovery, pairing, v1.8 Settings with 中文/English switching, in-app GitHub Releases updater, GitHub issue link, WeChat tip panel, logs, GitHub footer) |
| `gui/build_app.sh` | Compiles the console, assembles the app bundle, signs it |
| `gui/github_mark.png` | GitHub mark used in the in-app footer link |
| `gui/wechat_qr.jpg` | WeChat tip QR image bundled into the Settings page |

## Running from source / 从源码运行

`build_app.sh` writes `DuoCast.app` one level above `macos/`. Move it to `/Applications` before
running; macOS protects Desktop folders and ScreenCaptureKit helper processes launched from Desktop
can get stuck on a folder-permission prompt.

`build_app.sh` 生成的 `DuoCast.app` 位于 `macos/` 的上一级目录。请先移动到「应用程序」再运行；
macOS 会保护「桌面」目录，从桌面路径启动可能导致文件夹授权弹窗卡住。