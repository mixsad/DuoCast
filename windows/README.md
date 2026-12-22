# Windows build notes / Windows 构建说明

See the [root README](../README.md) for features, downloads, and usage.
功能、下载与使用说明见[根目录 README](../README.md)。

## Requirements / 环境

- Visual Studio 2022 (MSVC 14.x) and Windows SDK 10.0.22621+
- .NET Framework 4.8 (built into Windows 10/11) for the WPF console
- Build scripts check `D:\apps\vs\VC\Auxiliary\Build\vcvars64.bat` first and then the default
  `C:\Program Files\Microsoft Visual Studio\2022\Community\...` path.

## Build / 构建

```bat
cd windows\windows
build_console.bat
```

This compiles the receiver kernel (`DuoCastReceiver.exe`) and sender kernel (`DuoCastSender.exe`),
then embeds both plus `console.xaml`, `wechat_qr.jpg` and `duocast_icon.png` into a single `..\dist\DuoCast.exe`.

脚本会编译接收内核 `DuoCastReceiver.exe` 与发送内核 `DuoCastSender.exe`，再把两者与
`console.xaml` 一起嵌入单一的 `..\dist\DuoCast.exe`。

## Structure / 目录

| Path | Purpose |
|---|---|
| `windows/console.xaml` | WPF dark console (receive / send panels, device list, HDR switch, v1.11 Settings with instant 中文/English switching, updater UI, GitHub issue link, WeChat tip panel, GitHub footer) |
| `windows/DuoCastConsole.cs` | Console logic, wired-first LAN discovery (Thunderbolt / USB NIC detection, Wired/Wi-Fi badges), pairing, `--bind-ip` selection, embedded kernel extraction, v1.11 settings/i18n and GitHub Releases updater with automatic mirror fallback |
| `windows/duocast_receiver.cpp` | Receive Mac stream, hardware H.264/HEVC decode, D3D11 present |
| `windows/duocast_sender_win.cpp` | Capture Windows desktop, hardware encode, UDP send |
| `windows/build_console.bat` | One-command build for the single-file client |
| `windows/duocast.ico` | Multi-resolution Windows icon (16–256 px, used for the EXE/taskbar) |
| `windows/duocast_icon.png` | Brand icon embedded into the WPF console header/settings/about |
| `tools/test_sender.py`, `tools/test_input.py` | Protocol test helpers (no Mac required) |

## Runtime notes / 运行提示

- The app extracts the embedded kernels to `%LOCALAPPDATA%\DuoCast\bin` on first launch.
- UI preferences (such as the chosen language) are stored in `%LOCALAPPDATA%\DuoCast\console_prefs.txt`.
- Logs live in `%LOCALAPPDATA%\DuoCast\`.
- The v1.11 in-app updater checks `api.github.com`, downloads `DuoCast-v*-Windows.zip`, verifies and replaces `DuoCast.exe`, then restarts automatically; when direct GitHub downloads are unreachable it falls back to HTTPS mirrors.
- Allow TCP/UDP `47777` and UDP `47779` on private networks in Windows Firewall.
- Wired links: Thunderbolt / USB4 networking (Thunderbolt Networking adapter), USB Ethernet adapters, and USB network sharing (RNDIS/NCM) are detected as wired. Windows console discovery replies advertise the local IP of the interface facing the requester, keeps the wired endpoint when a device appears on both Wi-Fi and wired, and passes `--bind-ip <local-ip>` to `DuoCastSender.exe`. If a new direct-link adapter is classified as a Public network, allow `DuoCast.exe` there as well (or set the adapter to Private).
- HDR10 receive requires the Microsoft HEVC Video Extension and Windows HDR enabled on the display;
  HDR10 send requires a GPU with HEVC Main10 hardware encoding.
- v1.11 adds wired-first connection support and keeps the v1.10.1 split macOS packaging (Apple Silicon and Intel packages are separate).

- 首次启动会把内嵌内核释放到 `%LOCALAPPDATA%\DuoCast\bin`，日志位于 `%LOCALAPPDATA%\DuoCast\`。
- 请在 Windows 防火墙中允许专用网络访问 TCP/UDP `47777` 与 UDP `47779`。
- 有线连接：Thunderbolt / USB4 网络（Thunderbolt Networking 网卡）、USB 网卡与 USB 网络共享（RNDIS/NCM）会被识别为有线；发现应答按请求来源返回正确 IP，同一设备同时经 Wi-Fi 与有线应答时保留有线地址，并给 `DuoCastSender.exe` 传入 `--bind-ip <本机 IP>`。如果新有线网络被 Windows 识别为「公用网络」，也请允许 `DuoCast.exe` 通过防火墙（或将该网络设为专用网络）。
- HDR10 接收需要系统已安装 HEVC 视频扩展且显示器开启 Windows HDR；HDR10 发送需要支持 HEVC Main10 硬编的显卡。