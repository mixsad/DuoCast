# macOS build notes / macOS 构建说明

See the [root README](../README.md) for features, downloads, and usage.
功能、下载与使用说明见[根目录 README](../README.md)。

## Requirements / 环境

- macOS 14+ — **Apple Silicon and Intel (Universal 2)**; HDR capture needs Apple Silicon + macOS 15+ (Intel Macs cast SDR H.264)
- Xcode Command Line Tools (`swiftc`, `clang`, `lipo`, `codesign`)

## Build / 构建

```bash
cd macos

./build_sender.sh          # duocast-sender  (arm64 + x86_64 Universal; Objective-C / ScreenCaptureKit / VideoToolbox)
./build_receiver.sh        # duocast-receiver (arm64 + x86_64 Universal; Objective-C++ / VideoToolbox + AVSampleBufferDisplayLayer)

cd gui
./setup_signing_cert.sh   # one-time: create and trust "DuoCast Local Signer"
./build_app.sh            # outputs ../DuoCast.app (Universal staging bundle with GUI + kernels + icon)

cd ..
./package_release.sh /tmp/duocast-release
# -> DuoCast-v<ver>-macOS-AppleSilicon.zip  (arm64 only, unzips to DuoCast.app)
# -> DuoCast-v<ver>-macOS-Intel.zip         (x86_64 only, unzips to DuoCast.app)
# Do NOT publish the Universal staging DuoCast.app as a single combined macOS zip.
```

Both native build scripts compile `arm64` and `x86_64` slices separately and merge them with
`lipo`. `build_app.sh` does the same for the SwiftUI console, then copies the Universal kernels
into `Contents/Resources`. If `gui/icon_1024.png` is newer than `gui/AppIcon.icns` (or the `.icns` is
missing), `build_app.sh` regenerates the icon set automatically. Verify with `lipo -archs DuoCast.app/Contents/{MacOS/DuoCast,Resources/duocast-sender,Resources/duocast-receiver}`.

两个原生构建脚本会分别编译 `arm64` 与 `x86_64` 切片并用 `lipo` 合并；`build_app.sh` 同样把 SwiftUI 控制台编为通用二进制，并把通用内核放进 `Contents/Resources`。

If the local signing certificate already exists, `build_app.sh` uses it so macOS Screen Recording
and Accessibility permissions survive rebuilds. Without it, the script falls back to ad-hoc signing.

若已运行过 `setup_signing_cert.sh`，`build_app.sh` 会复用固定证书签名，系统权限在重新构建后仍然有效；
找不到证书时才会退回 ad-hoc 签名。

## Structure / 目录

| Path | Purpose |
|---|---|
| `duocast_sender.m` | Virtual display + capture + VideoToolbox encode (hardware→software fallback on Intel) + NEON/SSE2 frame-diff + UDP transport + `--bind-ip` wired egress binding |
| `duocast-receiver.mm` | Receive Windows desktop, VideoToolbox decode, display layer, real GPU name in discovery |
| `gui/DuoCastApp.swift` | SwiftUI console (wired-first discovery with Thunderbolt Bridge / USB NIC detection, pairing, v1.11 Settings with 中文/English switching, in-app GitHub Releases updater, GitHub issue link, WeChat tip panel, logs, GitHub footer, Metal GPU name detection) |
| `gui/build_app.sh` | Compiles the console, rebuilds the `.icns` from the icon master when needed, assembles the Universal staging app bundle, signs it |
| `package_release.sh` | Splits the Universal staging app into separate arm64 (`AppleSilicon`) and x86_64 (`Intel`) apps and GitHub release zips |
| `gui/icon_1024.png` | 1024×1024 icon master (transparent margin, used by README and to derive `AppIcon.icns`) |
| `gui/AppIcon.icns` | macOS app icon generated from `icon_1024.png` |
| `gui/github_mark.png` | GitHub mark used in the in-app footer link |
| `gui/wechat_qr.jpg` | WeChat tip QR image bundled into the Settings page |

## Running from source / 从源码运行

`build_app.sh` writes `DuoCast.app` one level above `macos/`. Move it to `/Applications` before
running; macOS protects Desktop folders and ScreenCaptureKit helper processes launched from Desktop
can get stuck on a folder-permission prompt.

`build_app.sh` 生成的 `DuoCast.app` 位于 `macos/` 的上一级目录。请先移动到「应用程序」再运行；
macOS 会保护「桌面」目录，从桌面路径启动可能导致文件夹授权弹窗卡住。

## Wired link / 有线连接

DuoCast relies on an IP network provided by macOS and Windows: a Thunderbolt / USB4 cable
(Thunderbolt Bridge, usually `bridge0`), a USB-C / USB Ethernet adapter with a cable, or USB
network sharing (RNDIS/NCM). A plain USB-C charging/data cable does not create a network by
itself. Discovery enumerates every active IPv4 interface; replies advertise the IP of the
interface that received the request, and a device answering over both Wi-Fi and wired is kept
on its wired address. The sender receives `--bind-ip <local-ip>` from the console so TCP control
and UDP video leave through the wired NIC. Device rows show a Wired / Wi-Fi badge.

DuoCast 使用系统已提供的 IP 网络：Thunderbolt / USB4 线（Thunderbolt Bridge，通常是 `bridge0`）、
USB-C 转以太网网卡加网线，或 USB 网络共享（RNDIS/NCM）；普通 USB-C 充电/数据线不会自动组网。
发现会遍历所有启用的 IPv4 接口，应答返回请求来源接口的本机 IP；同一设备同时经 Wi-Fi 与有线
应答时优先使用有线地址。控制台给发送端传入 `--bind-ip <本机 IP>`，强制 TCP 控制与 UDP 视频
走有线网卡；设备列表显示「有线」/「Wi-Fi」徽标。详细接法与防火墙说明见根目录 README。
