DuoCast v1.11.0 for Windows
===========================

Turn an idle Windows laptop into a wireless (or wired) second screen for your
Mac — and send Windows to Mac, too.

What's new in v1.11.0
---------------------
- Wired connection support: Thunderbolt / USB4 networking (Thunderbolt
  Networking adapter), USB Ethernet adapters and USB network sharing
  (RNDIS/NCM) are detected automatically.
- Wired links are preferred when a Mac is reachable over both Wi-Fi and wired;
  the device list shows a "Wired" or "Wi-Fi" badge, and the sender binds its
  TCP/UDP sockets to the wired NIC (--bind-ip).
- A plain USB-C charging/data cable between two laptops does not create an IP
  network by itself. Use Thunderbolt / USB4, a USB Ethernet adapter + cable, or
  USB network sharing. The Mac and Windows desktop should get a 169.254.x.x or
  same-subnet IPv4 address on the direct-link adapter.
- Windows version aligned with macOS v1.11.0 (macOS downloads still split by
  chip: Apple Silicon and Intel packages).

Quick start
-----------
1. Put the Mac and this PC on the same Wi-Fi / LAN, or connect them with a
   Thunderbolt / USB4 cable or USB Ethernet adapter.
2. Run DuoCast.exe. Choose "接收 Mac 画面" to use this PC as a second screen,
   or "投屏到 Mac" to send this PC's desktop to a Mac.
3. On the Mac, open DuoCast.app and pick this device from the list. A green
   "有线 / Wired" badge means the link is using the wired adapter.
   (On macOS, download the AppleSilicon package for M-series Macs or the
   Intel package for Intel Macs from the Releases page.)

Notes
-----
- If Windows Firewall asks, allow DuoCast on private networks. For a direct
  Thunderbolt/USB-Ethernet link Windows may mark the new adapter as Public —
  allow DuoCast there too (or set that adapter to Private).
- HDR10 is optional and off by default; both sides must enable it.
- No installer or admin rights are required.
- Language, updates and support live behind the top-right "设置 / Settings" button.
- Project & source: https://github.com/mixsad/DuoCast

DuoCast v1.11.0 Windows 版
=========================
把闲置的 Windows 笔记本变成 Mac 的无线或有线副屏，也支持把 Windows 画面投到 Mac。

v1.11.0 更新亮点
---------------
- 新增有线连接支持：自动识别 Thunderbolt / USB4 网络（Thunderbolt Networking
  网卡）、USB 网卡与 USB 网络共享（RNDIS/NCM）。
- 同一台 Mac 同时经 Wi-Fi 与有线可发现时优先使用有线；设备列表显示「有线」/
  「Wi-Fi」徽标，发送端通过 --bind-ip 绑定有线网卡发送 TCP 控制与 UDP 视频。
- 普通 USB-C 充电/数据线不会自动组网；请使用 Thunderbolt / USB4 线、USB 网卡
  加网线，或 USB 网络共享。直连网卡通常自动获得 169.254.x.x 或同网段 IPv4。
- Windows 版本号与 macOS v1.11.0 对齐（macOS 仍按芯片分为 Apple Silicon 与
  Intel 两个独立安装包）。

快速开始
--------
1. 让 Mac 和这台电脑连接同一个 Wi-Fi / 局域网，或用 Thunderbolt / USB4 线、
   USB 网卡建立有线连接。
2. 运行 DuoCast.exe：选「接收 Mac 画面」把本机当作副屏；
   或选「投屏到 Mac」把本机桌面投到 Mac。
3. 在 Mac 上打开 DuoCast.app，在设备列表里选择这台电脑即可；绿色「有线 /
   Wired」徽标表示当前走有线网卡。
   （macOS 请按芯片下载：M 系列芯片选 AppleSilicon 包，Intel 芯片选 Intel 包。）

提示
----
- 首次运行如遇 Windows 防火墙提示，请在专用网络允许 DuoCast。直连的
  Thunderbolt / USB 网卡可能被识别为「公用网络」，也请允许 DuoCast 通过
  防火墙（或将该网卡设为专用网络）。
- HDR10 为可选功能，默认关闭，需要两端同时开启。
- 免安装、无需管理员权限即可运行。
- 语言、更新与支持作者都在右上角「设置 / Settings」中。
- 项目主页与源码：https://github.com/mixsad/DuoCast
