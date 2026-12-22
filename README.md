<div align="center">

<img src="docs/icon.png" width="116" alt="DuoCast app icon" />

# DuoCast

### 把闲置的笔记本，变成一块真正的无线副屏。
### Turn an idle laptop into a real wireless second screen.

<p>
  <a href="https://github.com/mixsad/DuoCast/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/mixsad/DuoCast?style=flat-square&label=release&color=0A84FF"></a>
  <img alt="Platform" src="https://img.shields.io/badge/platform-macOS%20%7C%20Windows-6E56CF?style=flat-square">
  <img alt="macOS Apple Silicon / Intel builds" src="https://img.shields.io/badge/macOS-Apple%20Silicon%20%7C%20Intel-6E56CF?style=flat-square">
  <img alt="License" src="https://img.shields.io/badge/license-Apache%202.0-3DA639?style=flat-square">
  <img alt="HDR10" src="https://img.shields.io/badge/HDR10-bidirectional-00A8A8?style=flat-square">
</p>

**简体中文** · [English](#-english)

</div>

---

## ✨ 中文

> **DuoCast 不是“投屏软件”，而是一块真正的扩展屏。**
> 把抽屉里那台吃灰的旧笔记本打开，它就能变成你主力电脑的第二块屏幕：不需要 HDMI 线、不需要采集卡，也不只是把主屏镜像过去——macOS 会把 DuoCast 创建的虚拟显示器当成一块真正的外接屏，窗口可以直接拖进去，鼠标从屏幕边缘滑过去就能继续工作。
> Mac ↔ Windows 双向可用：平时走 Wi-Fi；想要更稳的低延迟，也可以用 **Thunderbolt / USB4 或 USB 网卡有线直连**，DuoCast 会自动识别并优先走有线。

### 为什么值得把旧笔记本留下来

- **让闲置硬件重新上岗**：一台旧 Windows 笔记本 + 同一个 Wi-Fi，就能多出一块 2K 高刷副屏，不用拆机、不用装 Linux、不用改硬件。
- **是真扩展屏，不是单纯投屏**：Mac 端通过虚拟显示器（或指定已有屏幕）扩展桌面；浏览器的参考文档、终端、聊天窗口拖到副屏，主屏继续专注手头的工作。
- **自动发现，一点就连**：同一局域网自动列出设备（名称、机型、分辨率、刷新率、GPU），点击即可配对；记住上次配对的电脑，换 IP 也能自动更新。
- **有线连接优先（v1.11）**：自动识别 Thunderbolt Bridge（`bridge*`）、USB 网卡 / USB-C 转以太网、USB 网络共享（RNDIS/NCM）等有线接口；同一设备同时经 Wi-Fi 与有线应答时优先选有线，发送端用 `--bind-ip` 绑定有线出口网卡，设备列表显示「有线」／「Wi-Fi」标记；拔线后约 6–10 秒自动回落到 Wi-Fi。
- **高刷低延迟**：目标 120Hz（可选 60 / 90 / 120 / 144Hz），硬件 H.264 / HEVC 编码 + 自研 UDP 传输（分片、NACK 选择性重传、关键帧快速恢复、自适应码率 ABR）。
- **HDR10 双向可选**：HEVC Main10 10-bit（BT.2020 / PQ）；不满足条件时自动回退 SDR 或做色调映射，默认关闭、开启即用。
- **不打断你正在做的事**：接收窗口默认窗口化，不会一启动就全屏盖住所有应用；需要沉浸时再切全屏。Mac 端「一键关闭虚拟屏」会立即结束采集、编码和虚拟屏进程，性能占用马上清零。
- **轻量到只有一个客户端**：macOS 只有一个 `DuoCast.app`，Windows 只有一个 `DuoCast.exe`（收发内核已内嵌）；没有云端、没有账号、没有遥测，画面只在你的局域网里点对点流动。
- **Apple Silicon 与 Intel 分别打包（v1.10.1）**：macOS 不再把两种芯片合并成一个 Universal 包，而是提供 **Apple Silicon**（arm64）与 **Intel**（x86_64）两个独立的原生安装包，按需下载、不混淆；应用内更新会自动识别当前 Mac 芯片并选择对应包。Intel 端自动使用 SDR H.264 投屏，编码器按「低延迟硬件 → 标准硬件 → 软件」三级回退，x86_64 同样具备 SSE2 加速的同帧/微变化检测。
- **细节到位**：HiDPI 2× 渲染让文字更锐利；自动按接收端屏幕匹配画布 / 分辨率 / 帧率 / 码率；键鼠转发默认关闭，鼠标直接操作虚拟屏里的 Mac 窗口，指哪打哪。
- **原生质感的新图标（v1.10）**：极简扁平的“系统蓝双屏”图标，两块错位屏幕以负空间衔接；macOS 与 Windows 客户端、README 与设置页全部统一换新。
- **设置页、双语与应用内更新（v1.8）**：新增设置页，可即时切换 **简体中文 / English**；直接在软件内检查并下载 GitHub Releases 更新（Windows 在直连受限时自动切换镜像）；一键去 GitHub 提 Issue、微信扫码打赏，并配上按压回弹、面板展开与爱心粒子等细节动效。

### 界面预览

<p align="center">
  <img src="docs/screenshots/macos.png" width="49%" alt="DuoCast for macOS" />
  &nbsp;
  <img src="docs/screenshots/windows.png" width="49%" alt="DuoCast for Windows" />
</p>
<p align="center">
  <img src="docs/screenshots/settings-zh.png" width="49%" alt="DuoCast 设置页（简体中文）" />
  &nbsp;
  <img src="docs/screenshots/settings-en.png" width="49%" alt="DuoCast Settings (English)" />
</p>

### v1.11 更新亮点

- **有线连接支持（Thunderbolt / USB4 / USB 网卡）**：发现协议会遍历所有启用的 IPv4 接口（包括 Thunderbolt Bridge、USB-C 转以太网、RNDIS/NCM），应答按请求来源接口返回本机正确 IP。
- **有线自动优先**：同一台设备同时出现在 Wi-Fi 与有线时，Mac 与 Windows 两端都会优先保留有线地址；拔线后自动回落到 Wi-Fi，不用手动切换。
- **发送端绑定出口网卡**：Mac 与 Windows 发送端新增 `--bind-ip`，双网卡（Wi-Fi + 雷电桥 / USB 网卡）时强制从有线接口发送 TCP 控制与 UDP 视频，避免系统误走 Wi-Fi。
- **界面标识更清楚**：设备列表新增「有线」/「Wi-Fi」徽标与网卡名；Mac 设置页显示全部本机 IPv4 及网卡类型，方便确认有线地址。
- **普通 USB-C 数据线说明**：普通充电/数据线不会自动变成网线；可用的是系统已提供 IP 链路的 Thunderbolt / USB4 直连、USB 网卡 + 网线或 USB 网络共享，详见下方「有线直连怎么接」。

### v1.10.1 更新亮点（历史）

- **macOS 安装包按芯片拆分**：分别提供 `DuoCast-v1.10.1-macOS-AppleSilicon.zip`（arm64，M 系列芯片）与 `DuoCast-v1.10.1-macOS-Intel.zip`（x86_64，Intel 芯片），不再把两种架构塞进同一个 Universal 大包；每个包只保留对应架构的原生代码，下载更明确、体积更小。
- **应用内更新按芯片选包**：更新器会识别当前 Mac 是 Apple Silicon 还是 Intel，自动下载匹配的安装包，不会让 Intel Mac 误下 Apple Silicon 包；旧版通用命名资产仍保留兼容回退。
- **下载说明更清晰**：README 与 GitHub Release 用表格明确列出「你的 Mac 芯片 → 下载哪个文件」，并附「关于本机」判断方法，新手也不会混淆。
- **Windows 同步 v1.10.1**：版本号同步，功能与 v1.10 一致。

### v1.10 更新亮点（历史）

- **全新应用图标**：极简扁平的「系统蓝双屏」设计，macOS 与 Windows 客户端、README 与设置页全部统一换新。
- **跟进 v1.9 的全部能力**：原生 Intel 支持（现改为分架构安装包）、双向投屏、HDR10、智能发现、应用内更新与中英双语设置页均继续可用。

### v1.9 更新亮点（历史）

- **Intel Mac 原生支持**：控制台、发送端与接收端全部编译为 **arm64 + x86_64 通用二进制**，并加入三级 VideoToolbox 编码回退与 SSE2 帧差检测。
- **Windows 同步 v1.9**：版本号对齐，保证应用内更新正常衔接。

### v1.8 更新亮点（历史）

- **全新设置页**：界面语言一键切换（简体中文 / English），所有主界面与设置页文案即时更新，并在本机记住你的选择。
- **应用内检查并安装更新**：直接读取 GitHub Releases，发现新版本后可查看发布说明、一键下载并自动替换重启；Windows 端带文件校验，并在直连 GitHub 受限时自动切换可用镜像。
- **联系与支持**：设置页内置「在 GitHub 提 Issue」和「微信打赏」按钮，扫码即可支持作者。
- **更细腻的动效**：按钮按压回弹、打赏面板展开、爱心粒子等细节按迪士尼动画原则打磨，主次动作分层更自然。
- **许可证升级**：项目开源协议更新为 **Apache License 2.0**。

### 下载安装

前往 **[Releases](https://github.com/mixsad/DuoCast/releases/latest)** 下载最新版：

| 平台 / 芯片 | 下载文件 | 说明 |
|---|---|---|
| macOS · **Apple Silicon**（M1 / M2 / M3 / M4 等） | `DuoCast-v1.11.0-macOS-AppleSilicon.zip` | 解压后把 `DuoCast.app` 拖进「应用程序」；**arm64 原生包，仅用于 Apple 芯片 Mac**；首次打开需授予「屏幕录制」权限（键鼠转发才需要「辅助功能」） |
| macOS · **Intel**（Intel Core i5 / i7 / i9 等） | `DuoCast-v1.11.0-macOS-Intel.zip` | 解压后把 `DuoCast.app` 拖进「应用程序」；**x86_64 原生包，仅用于 Intel 芯片 Mac**；Intel 端投屏使用 SDR H.264 |
| Windows | `DuoCast-v1.11.0-Windows.zip` | 解压后运行 `DuoCast.exe`，免安装、无需管理员权限；首次运行如遇防火墙提示请允许专用网络 |

**不知道自己是什么芯片？** 点击屏幕左上角的苹果菜单  →「关于本机」：显示「**芯片：Apple M1 / M2 / M3 / M4…**」就下载 **AppleSilicon** 包；显示「**处理器：Intel Core i5 / i7 / i9…**」就下载 **Intel** 包。两个 macOS 包不能混用；应用内更新会自动选择匹配当前芯片的那一个。

**环境要求**：macOS 14+（Apple Silicon 与 Intel 分别提供原生安装包；Intel Mac 投屏使用 SDR H.264；HDR 采集需要 Apple Silicon + macOS 15+）· Windows 10 1803+ / Windows 11（64 位）· 两台电脑连接同一个 Wi-Fi / 局域网，或用 **Thunderbolt / USB4、USB 网卡 + 网线**建立有线连接（普通 USB-C 数据线不能直接组网）。

### 三步开始

1. **两台电脑连同一个 Wi-Fi**（5GHz 更稳），分别打开两端的 DuoCast；如果两台之间能接 Thunderbolt / USB4 或 USB 网卡，DuoCast 会自动优先走有线。
2. **Windows 端**（当副屏的那台旧笔记本）：选择 **「接收 Mac 画面」**，保持程序打开；它会自动出现在局域网设备列表里。
3. **Mac 端**：选择 **「投屏到 Windows」**，在「Windows 设备」里点选那台电脑 → 点 **「启动发送」**。随后 macOS 会多出一块 **DuoCast Virtual Display**，把窗口拖进去即可。

<details>
<summary><b>有线直连怎么接（Thunderbolt / USB4、USB 网卡）</b></summary>

DuoCast 使用操作系统已有的 IP 网络，不需要单独安装驱动。**普通 USB-C 充电 / 数据线连接两台笔记本不会自动变成网线**（除非两端都支持 Thunderbolt / USB4，或使用 USB-C 转以太网网卡）。可落地的有线方式：

1. **Thunderbolt / USB4 直连（最推荐）**：用 Thunderbolt / USB4 线连接两台电脑的雷电 / USB4 口。Mac 在「系统设置 → 网络」出现「Thunderbolt Bridge」（`bridge0`），Windows 在「网络连接」出现 Thunderbolt Networking 网卡。系统通常会自动分配 `169.254.x.x` 链路本地地址；若没有，请给两端手动设置同网段 IPv4（例如 `10.10.10.1/24` 与 `10.10.10.2/24`，网关留空）。
2. **USB-C / USB 网卡 + 网线**：用 USB-C 转以太网网卡（或笔记本自带 RJ45）加普通网线直连，或通过路由器 / 交换机；系统 DHCP 自动获取地址即可。
3. **USB 网络共享（RNDIS / NCM）**：手机 USB 共享网络或支持 USB Gadget 的设备会给电脑增加一块网络接口，DuoCast 同样会识别为有线。
4. **打开即用**：两端打开 DuoCast，设备列表里会出现「有线 · 网卡名」徽标；点击配对即可。同一台电脑同时连 Wi-Fi 与有线时，DuoCast 自动优先有线，并让发送端绑定有线出口网卡；拔掉有线后约 6–10 秒自动回落到 Wi-Fi。
5. **防火墙与兜底**：Windows 可能把新有线网络识别为「公用网络」，请允许 DuoCast 通过防火墙（或把该网络设为专用网络），并放行 TCP / UDP `47777` 与 UDP `47779`。若自动发现被拦截，可在 Mac 端「手动连接」里直接填写对端有线 IP（Windows 端填写方式见 `windows/README.md`）。

</details>

想把 Windows 投到 Mac？两端各切换一次：Windows 选 **「投屏到 Mac」**，Mac 选 **「接收 Windows 画面」**，然后在设备列表选择对方。

<details>
<summary><b>首次使用可能遇到的权限提示</b></summary>

- **macOS 屏幕录制**：首次启动会自动弹出授权框；没有弹出时在 App 右上角「权限与设置」里手动请求。授权后需要**重新打开 App** 才生效。
- **macOS 本地网络**：首次发现设备时选择「允许」，否则自动发现列表会为空（仍可在「手动连接」里填 IP）。
- **macOS 辅助功能**：只有打开「转发键鼠到 Windows 本机」时才需要，默认不用授权；关闭转发时，鼠标键盘直接操作虚拟屏里的 Mac 窗口，光标随画面一起传输。
- **Windows 防火墙**：第一次运行可能弹出 Windows 防火墙提示，勾选「专用网络」并允许访问；如果没有弹出但仍连不上，请放行 TCP / UDP `47777` 与 UDP `47779`。

</details>

### 工作原理

```text
Mac（发送端）                                        Windows（接收端）
─────────────────────────────────────────────────────────────────────────────
CGVirtualDisplay  ──►  真正的扩展桌面 / HiDPI 2×
ScreenCaptureKit 抓取画面 ── H.264 / HEVC Main10 ──►  Media Foundation / D3D11 硬件解码
VideoToolbox 硬件编码           UDP + NACK            D3D11 上屏（窗口 / 全屏）
   │  TCP 47777  控制、配置、键鼠                    ▲
   └─────────────────────────────────────────────────┘
            UDP 47779  局域网自动发现与设备信息（JSON）
```

- **视频**：UDP 分片传输，接收端按缺口发 NACK，发送端从历史缓冲选择性重传；超时帧请求立即补关键帧；拥塞时 ABR 平滑降码率，随机丢包被重传恢复时不误降。
- **发现**：两端常驻 UDP 47779，在所有启用的 IPv4 接口（Wi-Fi 与有线）广播；应答按请求来源接口返回本机正确 IP，设备名称、型号、屏幕分辨率 / 刷新率、GPU、忙闲状态与 HDR 能力自动交换，并标记连接类型（有线 / Wi-Fi）；配对记录按稳定设备 ID 保存。
- **输入**：默认不转发键鼠，macOS 原生处理虚拟屏里的交互；开启转发后支持鼠标、滚轮、键盘与 Unicode 文本注入。

### 实测参考（M1 Pro ↔ 拯救者 R9000P 2022 / RTX 3060 Laptop，Wi-Fi）

| 场景 | 实测 |
|---|---|
| 虚拟屏 2560×1600@60 推流 / 解码 | 50–62 fps，drops = 0，NACK ~10/s |
| 虚拟屏采集 + VideoToolbox 编码 | 97–106 fps（2560×1600 采集缩放输出 1920×1200） |
| Windows 解码 + 纹理上传 | 约 2.8 ms / 帧 |
| HDR10 1080p@60 | 接收端 61–64 fps、零丢帧、约 3.4 Mbps |
| 延迟量级 | 约 10–20 ms（不含显示器响应） |

> 实际帧率取决于两台电脑的编码器能力、分辨率、刷新率与 Wi-Fi 环境；120Hz 是目标刷新率，不保证每台机器都跑满。

### 从源码构建

<details>
<summary><b>macOS（SwiftUI + Objective-C + ScreenCaptureKit）</b></summary>

需要 macOS 14+ 与 Xcode Command Line Tools。构建脚本会分别编译 `arm64` 与 `x86_64` 切片并 `lipo` 合并为通用二进制。

```bash
cd macos
./build_sender.sh          # 构建通用 duocast-sender（arm64 + x86_64）
./build_receiver.sh        # 构建通用 duocast-receiver（arm64 + x86_64）
cd gui
./setup_signing_cert.sh   # 一次性：生成并信任本机固定签名证书（保留 TCC 权限）
./build_app.sh            # 生成 ../DuoCast.app（Universal 暂存包，macos 同级目录）
cd ..
./package_release.sh /tmp/duocast-release
# 拆出分发用的单架构包：
#   DuoCast-v<版本>-macOS-AppleSilicon.zip（arm64）
#   DuoCast-v<版本>-macOS-Intel.zip（x86_64）
```

`build_app.sh` 会把通用 `DuoCast` 控制台、`duocast-sender`、`duocast-receiver` 与图标打进同一个暂存 App 包，并自动签名。**发布时不要直接上传这个 Universal 暂存包**，请用 `package_release.sh` 按芯片拆成 `AppleSilicon` 与 `Intel` 两个独立 zip。用 `lipo -archs` 可确认对应包只包含单一架构（`arm64` 或 `x86_64`）。

</details>

<details>
<summary><b>Windows（C++ / Win32 / D3D11 + WPF 控制台）</b></summary>

需要 Visual Studio 2022（MSVC 14.x）、Windows SDK 与 .NET Framework 4.8（Windows 10/11 自带）。

```bat
cd windows\windows
build_console.bat
```

脚本会依次编译接收内核、发送内核，再把两者与 `console.xaml` 一起嵌入 `dist\DuoCast.exe`，最终只需分发一个 exe。

</details>

### 已知限制

- **不保证 120fps 满帧**：120Hz 是虚拟屏刷新率与采集 / 编码目标；M1 Pro 在 1080p–2K 下约 90–105 fps，2560×1600 原生@120 受硬件编码器吞吐限制。Intel Mac 使用 SDR H.264，实际帧率取决于该机型的 VideoToolbox / 独显编码器能力。
- **仅限可信局域网**：当前视频与输入通道未加密，不要把端口映射到公网；适合家里 / 办公室同一 Wi-Fi 或直连网线。
- **不含音频与剪贴板同步**：专注把画面和基础键鼠做好。
- **HDR10 采集需要 Apple Silicon + macOS 15+**：Intel Mac 发送端自动使用 SDR H.264；Windows 接收 HDR 需要系统 HEVC 视频扩展且显示器开启 Windows HDR；发送端需要支持 HEVC Main10 硬编的显卡。
- **不同版本请同时升级**：发现协议与传输协议在 v1.5–v1.11.0 持续演进，两端保持同一版本体验最佳。

### 给个 Star ⭐

如果 DuoCast 让你那台闲置笔记本重新派上了用场，欢迎在 GitHub 点一个 **Star**，或者把项目分享给同样需要副屏的朋友——这是项目继续更新的最大动力。

[⬆ 回到顶部](#duocast) · [English ↓](#-english)

---

## ✨ English

> **DuoCast is not just another screen-mirroring app — it is a real extended display.**
> Open that old laptop sitting in your drawer and turn it into a genuine second screen for your main computer. No HDMI cable, no capture card, and no mirroring-only trick: macOS treats the virtual display created by DuoCast as a real external monitor. Drag windows onto it, move your cursor across the screen edge, and keep working.
> It works both ways: a spare Windows laptop can become a second screen for your Mac, and a Mac can also receive a Windows desktop. It runs over Wi-Fi, or over a **Thunderbolt / USB4 or USB Ethernet wired link** that DuoCast detects and prefers automatically.

### Why keep that old laptop around

- **Give idle hardware a second life**: an old Windows laptop plus the Wi-Fi you already have becomes an extra 2K high-refresh display. No disassembly, no Linux install, no hardware mods.
- **A true extended display, not just casting**: the Mac extends its desktop through a virtual monitor (or an existing display). Put reference docs, a terminal, or chat on the second screen while your main display stays focused.
- **Zero-config discovery, one-click pairing**: DuoCast lists devices on the same LAN with name, model, resolution, refresh rate, and GPU. Pick one to pair; the last paired device is remembered and updates automatically if its IP changes.
- **Wired-first (v1.11)**: detects Thunderbolt Bridge (`bridge*`), USB Ethernet / USB-C adapters, and USB network sharing (RNDIS/NCM). When one device answers over both Wi-Fi and wired, the wired address wins; the sender binds its TCP/UDP sockets to the wired NIC with `--bind-ip`, and the device list shows a Wired or Wi-Fi badge. Unplug the cable and it falls back to Wi-Fi within ~6–10 seconds.
- **High refresh, low latency**: up to 120Hz (60 / 90 / 120 / 144Hz presets), hardware H.264 / HEVC encoding, and a custom UDP transport with fragmentation, selective NACK retransmission, fast keyframe recovery, and adaptive bitrate (ABR).
- **Optional HDR10 in both directions**: HEVC Main10 10-bit (BT.2020 / PQ), with automatic SDR fallback or tone mapping when HDR is unavailable. Off by default, one switch to enable.
- **Never gets in your way**: the receiver opens in a window by default instead of covering everything on launch; switch to fullscreen when you want it. On macOS, **Close Virtual Display** immediately stops capture, encoding, and the virtual display so the performance cost drops to zero.
- **One client per platform, no bloat**: a single `DuoCast.app` on macOS and a single `DuoCast.exe` on Windows (both sender and receiver kernels embedded). No cloud, no account, no telemetry — pixels only travel peer-to-peer on your LAN.
- **Separate Apple Silicon and Intel builds (v1.10.1)**: macOS no longer bundles both architectures into one Universal download. Instead, there are two native packages — **Apple Silicon** (arm64) and **Intel** (x86_64) — so it is obvious which file to grab, and the in-app updater automatically picks the one matching your Mac. Intel Macs cast SDR H.264, with a three-tier VideoToolbox fallback (low-latency hardware → standard hardware → software) and SSE2-accelerated frame-difference detection on x86_64.
- **Thoughtful details**: HiDPI 2× rendering keeps text crisp; canvas, stream resolution, frame rate, and bitrate auto-adapt to the receiver's display. Cursor and keyboard forwarding is off by default, so you simply operate Mac windows inside the virtual display with native precision.
- **Native-feeling new icon (v1.10)**: a minimal flat “system blue dual-screen” mark where two offset screens connect through negative space; applied across the macOS and Windows clients, README and Settings.
- **Settings, bilingual UI & in-app updates (v1.8)**: switch between 简体中文 and English instantly from the new Settings page; check and download GitHub Releases updates without leaving the app (Windows falls back to mirrors automatically when GitHub is restricted); open a GitHub Issue, tip via WeChat QR, with tactile press/spring motion and heart-particle details.

### Screenshots

<p align="center">
  <img src="docs/screenshots/macos.png" width="49%" alt="DuoCast for macOS" />
  &nbsp;
  <img src="docs/screenshots/windows.png" width="49%" alt="DuoCast for Windows" />
</p>
<p align="center">
  <img src="docs/screenshots/settings-zh.png" width="49%" alt="DuoCast Settings (简体中文)" />
  &nbsp;
  <img src="docs/screenshots/settings-en.png" width="49%" alt="DuoCast Settings (English)" />
</p>

### What's new in v1.11

- **Wired connection support (Thunderbolt / USB4 / USB Ethernet)**: discovery broadcasts across every active IPv4 interface (including Thunderbolt Bridge, USB-C Ethernet adapters, and RNDIS/NCM), and replies advertise the local IP of the interface the request arrived on.
- **Wired preferred automatically**: when a device answers over both Wi-Fi and wired, both macOS and Windows keep the wired endpoint; unplugging the cable falls back to Wi-Fi automatically.
- **Sender binds the egress NIC**: the macOS and Windows senders accept `--bind-ip`, forcing TCP control and UDP video out of the wired interface on dual-NIC machines instead of letting the OS pick Wi-Fi.
- **Clearer link status**: device rows show a Wired / Wi-Fi badge plus the interface name; macOS Settings lists all local IPv4 addresses with their interface types.
- **Note on plain USB-C cables**: a regular USB-C charging/data cable between two laptops does not create an IP network by itself. Use Thunderbolt / USB4 networking, a USB Ethernet adapter + cable, or USB network sharing — see “How to set up a wired link” below.

### What's new in v1.10.1 (previous)

- **Split macOS downloads by chip**: `DuoCast-v1.10.1-macOS-AppleSilicon.zip` (arm64, M-series) and `DuoCast-v1.10.1-macOS-Intel.zip` (x86_64, Intel) are now separate native packages — no more one-size-fits-both Universal bundle.
- **Chip-aware in-app updates**: the updater detects whether it is running on Apple Silicon or Intel and downloads the matching package, so an Intel Mac can never accidentally pull the Apple Silicon build.
- **Clearer download guidance**: README and GitHub Release now spell out “your Mac’s chip → which file to download”, including how to check “About This Mac”.
- **Windows synced to v1.10.1**: version aligned, functionality unchanged from v1.10.

### What's new in v1.10 (previous)

- **New app icon**: the minimal flat “system blue dual-screen” mark, applied across all macOS and Windows clients, README and Settings.
- **All v1.9 capabilities included**: native Intel support (now via separate architecture packages), bidirectional casting, HDR10, LAN discovery, in-app updates and the bilingual Settings page.

### What's new in v1.9 (previous)

- **Native Intel Mac support**: console, sender and receiver are all **arm64 + x86_64 Universal binaries**, with a three-tier VideoToolbox fallback and SSE2 frame-difference detection.
- **Windows synced to v1.9**: version aligned so in-app updates connect cleanly.

### What's new in v1.8 (previous)

- **Brand-new Settings page**: switch the entire console between 简体中文 and English instantly; the choice is remembered on this device.
- **In-app update check & install**: reads GitHub Releases directly, shows release notes, downloads the update, verifies it, replaces the app, and restarts automatically. The Windows updater also falls back to working mirrors when direct GitHub access is restricted.
- **Contact & support**: one-click “Open a GitHub Issue” and a WeChat tip card with QR code right in Settings.
- **Refined motion**: press-and-spring button feedback, an expanding tip panel, and heart-particle details follow Disney animation principles with clear primary/secondary action layering.
- **License upgrade**: the project is now released under the **Apache License 2.0**.

### Download

Get the latest build from **[Releases](https://github.com/mixsad/DuoCast/releases/latest)**:

| Platform / Chip | File | Notes |
|---|---|---|
| macOS · **Apple Silicon** (M1 / M2 / M3 / M4, etc.) | `DuoCast-v1.11.0-macOS-AppleSilicon.zip` | Unzip and move `DuoCast.app` to Applications. **arm64 native build — only for Apple-silicon Macs.** Grant **Screen Recording** on first launch; **Accessibility** is only needed for input forwarding. |
| macOS · **Intel** (Intel Core i5 / i7 / i9, etc.) | `DuoCast-v1.11.0-macOS-Intel.zip` | Unzip and move `DuoCast.app` to Applications. **x86_64 native build — only for Intel Macs.** Intel Macs cast SDR H.264. |
| Windows | `DuoCast-v1.11.0-Windows.zip` | Unzip and run `DuoCast.exe`. No installer or admin rights required. If Windows Firewall prompts, allow private networks. |

**Not sure which chip you have?** Click the Apple menu  → **About This Mac**: if it says **“Chip: Apple M1 / M2 / M3 / M4…”**, download the **AppleSilicon** package; if it says **“Processor: Intel Core i5 / i7 / i9…”**, download the **Intel** package. The two macOS packages are not interchangeable; the in-app updater automatically selects the right one for your Mac.

**Requirements**: macOS 14+ (separate native builds for Apple Silicon and Intel; Intel Macs cast SDR H.264; HDR capture requires Apple Silicon + macOS 15+) · Windows 10 1803+ / Windows 11 (64-bit) · both computers on the same Wi-Fi or LAN, or connected by a **Thunderbolt / USB4 link or USB Ethernet adapter + cable** (a plain USB-C charging/data cable does not create a network by itself).

### Quick start

1. **Connect both computers to the same Wi-Fi** (5GHz is smoother) and open DuoCast on both ends. If a Thunderbolt / USB4 link or USB Ethernet adapter is available, DuoCast prefers it automatically.
2. **Windows side** (the spare laptop acting as the second screen): choose **“接收 Mac 画面” (Receive Mac screen)** and leave it open. It will appear in the LAN device list automatically.
3. **Mac side**: choose **“投屏到 Windows” (Cast to Windows)**, select the Windows PC under **Windows 设备**, and click **“启动发送” (Start)**. A **DuoCast Virtual Display** appears in macOS; drag your windows into it.

<details>
<summary><b>How to set up a wired link (Thunderbolt / USB4, USB Ethernet)</b></summary>

DuoCast uses the IP network already provided by your operating system — no extra driver is needed. **A regular USB-C charging/data cable between two laptops does not become an Ethernet cable by itself** (unless both ends support Thunderbolt / USB4, or you use a USB-C to Ethernet adapter). Practical wired setups:

1. **Thunderbolt / USB4 direct link (recommended)**: connect both computers' Thunderbolt / USB4 ports with a Thunderbolt / USB4 cable. macOS shows **Thunderbolt Bridge** (`bridge0`) under System Settings → Network; Windows shows a Thunderbolt Networking adapter under Network Connections. Both usually get a `169.254.x.x` link-local address automatically; if not, assign manual IPv4 addresses in the same subnet (for example `10.10.10.1/24` and `10.10.10.2/24`, gateway blank).
2. **USB-C / USB Ethernet adapter + cable**: use a USB-C to Ethernet adapter (or a built-in RJ45 port) with a standard Ethernet cable, either directly or through a router/switch. DHCP just works.
3. **USB network sharing (RNDIS / NCM)**: phone USB tethering or a USB-gadget-capable device adds a network interface that DuoCast also recognizes as wired.
4. **Just open DuoCast**: the device row shows a **Wired · interface** badge; click to pair. When a computer is on both Wi-Fi and wired, DuoCast keeps the wired endpoint and binds the sender to the wired NIC; unplugging the cable falls back to Wi-Fi within ~6–10 seconds.
5. **Firewall fallback**: Windows may classify a new direct-link adapter as a Public network. Allow DuoCast through Windows Firewall (or set that network to Private) and permit TCP/UDP `47777` and UDP `47779`. If discovery is blocked, enter the peer's wired IP manually on the Mac side (see `windows/README.md` for the Windows side).

</details>

Want to cast Windows to Mac instead? Switch both modes: **“投屏到 Mac”** on Windows and **“接收 Windows 画面”** on Mac, then pick the other computer from the list.

<details>
<summary><b>Permissions you may see on first launch</b></summary>

- **macOS Screen Recording**: macOS prompts automatically on first launch. If it does not, use **Permissions & Settings** in the top-right corner of the app. You must **reopen the app** after granting it.
- **macOS Local Network**: choose Allow when prompted during discovery, otherwise the automatic device list stays empty (manual IP connection still works).
- **macOS Accessibility**: only required when “Forward keyboard & mouse to Windows” is enabled. By default it stays off — the cursor and keyboard operate Mac windows inside the virtual display natively, and the cursor is captured with the video.
- **Windows Firewall**: allow private networks if prompted. If the connection still fails, allow TCP/UDP `47777` and UDP `47779`.

</details>

### How it works

```text
Mac (sender)                                       Windows (receiver)
─────────────────────────────────────────────────────────────────────────────
CGVirtualDisplay  ──►  real extended desktop / HiDPI 2×
ScreenCaptureKit capture ── H.264 / HEVC Main10 ──►  Media Foundation / D3D11 hardware decode
VideoToolbox hardware encode     UDP + NACK          D3D11 present (window / fullscreen)
   │  TCP 47777  control, config, input              ▲
   └─────────────────────────────────────────────────┘
            UDP 47779  LAN discovery & device info (JSON)
```

- **Video**: fragmented UDP with NACK-driven selective retransmission from a history buffer, immediate keyframe requests on frame loss, and smooth ABR on real congestion (packet loss recovered by NACK does not trigger a needless bitrate drop).
- **Discovery**: both ends answer on UDP 47779 across every active IPv4 interface (Wi-Fi and wired). Replies advertise the local IP of the interface the request came from and exchange name, model, display resolution / refresh rate, GPU, busy state, HDR capabilities, and link type (Wired / Wi-Fi). Pairing is stored by a stable device ID.
- **Input**: forwarding is off by default; when enabled, it supports mouse, wheel, keyboard, and Unicode text injection.

### Measured reference (M1 Pro ↔ Legion R9000P 2022 / RTX 3060 Laptop, Wi-Fi)

| Scenario | Result |
|---|---|
| 2560×1600@60 stream / decode | 50–62 fps, drops = 0, NACK ~10/s |
| Virtual display capture + VideoToolbox encode | 97–106 fps (2560×1600 captured, scaled to 1920×1200) |
| Windows decode + texture upload | ~2.8 ms / frame |
| HDR10 1080p@60 | receiver 61–64 fps, zero dropped frames, ~3.4 Mbps |
| Latency order | ~10–20 ms (excluding display response) |

> Actual frame rate depends on both machines' encoder throughput, resolution, refresh rate, and Wi-Fi conditions. 120Hz is the target refresh rate, not a guaranteed full-rate result on every machine.

### Build from source

<details>
<summary><b>macOS (SwiftUI + Objective-C + ScreenCaptureKit)</b></summary>

Requires macOS 14+ and Xcode Command Line Tools. The build scripts compile `arm64` and `x86_64` slices separately and merge them with `lipo` into Universal binaries.

```bash
cd macos
./build_sender.sh          # build Universal duocast-sender (arm64 + x86_64)
./build_receiver.sh        # build Universal duocast-receiver (arm64 + x86_64)
cd gui
./setup_signing_cert.sh   # once: create and trust a local signing certificate (keeps TCC permissions)
./build_app.sh            # produces ../DuoCast.app (Universal staging bundle)
cd ..
./package_release.sh /tmp/duocast-release
# split release downloads:
#   DuoCast-v<version>-macOS-AppleSilicon.zip (arm64)
#   DuoCast-v<version>-macOS-Intel.zip        (x86_64)
```

`build_app.sh` bundles the Universal SwiftUI console, `duocast-sender`, `duocast-receiver`, and the icons into one signed staging app. **Do not upload that Universal staging bundle as a release asset** — run `package_release.sh` to thin it into separate `AppleSilicon` and `Intel` zips. `lipo -archs` confirms each package contains only its own architecture (`arm64` or `x86_64`).

</details>

<details>
<summary><b>Windows (C++ / Win32 / D3D11 + WPF console)</b></summary>

Requires Visual Studio 2022 (MSVC 14.x), Windows SDK, and .NET Framework 4.8 (included in Windows 10/11).

```bat
cd windows\windows
build_console.bat
```

The script builds the receiver and sender kernels, then embeds both plus `console.xaml` into `dist\DuoCast.exe` — one file to ship.

</details>

### Known limitations

- **Not a guaranteed 120fps**: 120Hz is the virtual display refresh rate and capture / encode target. An M1 Pro reaches roughly 90–105 fps at 1080p–2K; native 2560×1600@120 exceeds its hardware encoder throughput. Intel Macs cast SDR H.264, and their real frame rate depends on the model's VideoToolbox / discrete GPU encoder.
- **Trusted LAN only**: video and input channels are currently unencrypted. Do not expose the ports to the public internet; use it at home or in a trusted office network.
- **No audio or clipboard sync**: the project focuses on a great picture and basic input.
- **HDR10 capture requires Apple Silicon + macOS 15+**: Intel Macs automatically send SDR H.264; the Windows HEVC Video Extension and Windows HDR enabled on the receiver are needed for HDR playback; the sender needs a GPU with HEVC Main10 hardware encoding.
- **Keep both ends on the same version**: discovery and transport evolved through v1.5–v1.11.0.

### Star the project ⭐

If DuoCast gives your idle laptop a meaningful second life, consider leaving a **Star** on GitHub or sharing it with someone who needs another screen. It is the best motivation to keep the project moving.

[⬆ Back to top](#duocast) · [中文 ↑](#-中文)

---

## License

[Apache License 2.0](LICENSE) · Copyright © 2026 [mixsad](https://github.com/mixsad)

DuoCast is free and open source. If it gives your idle laptop a second life, a ⭐ or a tip via the in-app WeChat QR is greatly appreciated.

[⬆ Back to top](#duocast)