// DuoCastApp.swift — DuoCast macOS 控制台（SwiftUI 桌面 App）
//
// 作用：用一个图形界面控制 duocast-sender：
//   · 启动 / 停止
//   · 是否创建虚拟显示器（关掉时改为推送一块已有显示器，不创建虚拟屏）
//   · 虚拟屏分辨率、刷新率 / 帧率、推流分辨率、码率、是否转发键鼠
//   · 实时状态（采集/编码 fps、发送 Mbps）与日志
//
// 父子进程：本 App 通过 Process 启动 App 包内的 Resources/duocast-sender（与本 App 同一套权限主体，
// 因此只需在「系统设置→隐私与安全性」里给 DuoCast 授予 屏幕录制 / 辅助功能）。
//
// 构建：见同目录 build_app.sh

import SwiftUI
import AppKit
import CoreGraphics
import ApplicationServices
import Darwin

// MARK: - Models

struct DisplayInfo: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String
    let pixelW: Int
    let pixelH: Int
    let refresh: Double
    let isMain: Bool

    var label: String {
        let prefix = isMain ? "主显示器 · " : ""
        let hz = refresh > 0 ? " @ \(Int(refresh.rounded()))Hz" : ""
        return "\(prefix)\(name) \(pixelW)×\(pixelH)\(hz)"
    }
}

struct ResPreset: Hashable {
    let w: Int
    let h: Int
    var label: String { "\(w) × \(h)" }
}

/// 控制台工作模式：Mac → Windows 副屏发送，或接收 Windows → Mac 投屏
enum AppMode: String {
    case send
    case receive
}

// MARK: - LAN discovery model

/// 局域网内发现的一台 DuoCast Windows 接收端（由 UDP 广播探测得到的身份/能力信息）
struct DiscoveredDevice: Identifiable, Hashable {
    let id: String              // 稳定设备 ID（Windows MachineGuid 哈希），换 IP 也不变
    var name: String            // 主机名或 --name 自定义名
    var model: String           // 机型（如 LENOVO 82RG）
    var ip: String
    var port: Int
    var discoverPort: Int
    var width: Int
    var height: Int
    var refresh: Int
    var monitors: Int
    var gpu: String
    var hwDec: Bool
    var busy: Bool
    var appVersion: String
    var hdr: Bool
    var lastSeen: Date

    var screenLabel: String {
        width > 0 && height > 0 ? "\(width)×\(height)@\(refresh)Hz" : "未知屏幕"
    }
    var detailLine: String {
        var parts: [String] = [screenLabel]
        if !gpu.isEmpty { parts.append(gpu) }
        parts.append(ip)
        if monitors > 1 { parts.append("共 \(monitors) 块屏") }
        if !hwDec { parts.append("硬件解码不可用（自动软解）") }
        return parts.joined(separator: " · ")
    }
}

/// 局域网自动发现：向 47779/UDP 广播 "DCDQ1"，接收各台 Windows 端回的 "DCDR1{json}"。
/// 按设备 ID 去重并记录存活时间，2 秒轮询一次；手动填 IP 的直连方式仍然保留作为兜底。
final class DiscoveryBrowser {
    static let defaultPort: UInt16 = 47779
    private let queue = DispatchQueue(label: "com.duocast.discovery", qos: .utility)
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var latest: [String: DiscoveredDevice] = [:]
    private var started = false
    var onUpdate: (([DiscoveredDevice]) -> Void)?

    func start() {
        queue.async { [weak self] in self?.startLocked() }
    }

    func probeNow() {
        queue.async { [weak self] in self?.sendProbe() }
    }

    private func startLocked() {
        guard !started else { return }
        let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard s >= 0 else { return }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = 0
        local.sin_addr.s_addr = INADDR_ANY
        let br = withUnsafePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        } }
        if br != 0 { close(s); return }
        let flags = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        fd = s
        started = true

        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        src.setEventHandler { [weak self] in self?.drainResponses() }
        src.setCancelHandler { close(s) }
        readSource = src
        src.resume()

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(1500), leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    private static func ipv4String(_ addr: in_addr) -> String {
        var a = addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a, &buf, socklen_t(buf.count))
        return String(cString: buf)
    }

    /// 所有本机 IPv4 网卡的定向广播地址 + 受限广播 255.255.255.255
    private static func broadcastTargets() -> [String] {
        var set = Set<String>(["255.255.255.255"])
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return Array(set) }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let flags = Int32(cur.pointee.ifa_flags)
            if (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0 && (flags & IFF_BROADCAST) != 0,
               let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
               let msa = cur.pointee.ifa_netmask {
                let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let m = msa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let b = (a & m) | ~m
                let addr = in_addr(s_addr: b)
                set.insert(ipv4String(addr))
            }
            p = cur.pointee.ifa_next
        }
        return Array(set)
    }

    private func sendProbe() {
        guard fd >= 0 else { return }
        let payload: [UInt8] = Array("DCDQ1".utf8)
        for host in DiscoveryBrowser.broadcastTargets() {
            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = CFSwapInt16HostToBig(DiscoveryBrowser.defaultPort)
            if inet_pton(AF_INET, host, &dst.sin_addr) == 1 {
                _ = withUnsafePointer(to: &dst) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, payload, payload.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                } }
            }
        }
    }

    private func tick() {
        sendProbe()
        let cutoff = Date().addingTimeInterval(-6.0)
        let before = latest.count
        latest = latest.filter { $0.value.lastSeen >= cutoff }
        if latest.count != before { publish() }
    }

    private func publish() {
        let list = latest.values.sorted { a, b in
            if a.name != b.name { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
            return a.id < b.id
        }
        DispatchQueue.main.async { [weak self] in self?.onUpdate?(list) }
    }

    private func drainResponses() {
        guard fd >= 0 else { return }
        var changed = false
        for _ in 0..<32 {
            var buf = [UInt8](repeating: 0, count: 4096)
            var from = sockaddr_in()
            var fl = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { fp in
                fp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                    recvfrom(fd, &buf, buf.count, 0, sp, &fl)
                }
            }
            if n <= 0 { break }
            let packet = Data(buf.prefix(n))
            guard packet.count > 5, packet.prefix(5) == Data("DCDR1".utf8) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: packet.dropFirst(5)) as? [String: Any] else { continue }
            // 只保留 Windows 电脑的应答；Mac 本机应答由 DiscoveryResponder 发出，不自我配对
            if ((obj["app"] as? String) ?? "").contains("Mac") { continue }
            let srcIP = DiscoveryBrowser.ipv4String(from.sin_addr)
            let jsonIP = (obj["ip"] as? String) ?? ""
            let ip = !srcIP.isEmpty && srcIP != "0.0.0.0" ? srcIP : jsonIP
            let id = (obj["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "ip-\(ip)-\((obj["port"] as? Int) ?? 47777)"
            let d = DiscoveredDevice(
                id: id,
                name: (obj["name"] as? String) ?? "Windows 电脑",
                model: (obj["model"] as? String) ?? "",
                ip: ip,
                port: (obj["port"] as? Int) ?? 47777,
                discoverPort: (obj["discoverPort"] as? Int) ?? Int(DiscoveryBrowser.defaultPort),
                width: (obj["width"] as? Int) ?? 0,
                height: (obj["height"] as? Int) ?? 0,
                refresh: (obj["refresh"] as? Int) ?? 60,
                monitors: (obj["monitors"] as? Int) ?? 1,
                gpu: (obj["gpu"] as? String) ?? "",
                hwDec: (obj["hwdec"] as? Bool) ?? true,
                busy: (obj["busy"] as? Bool) ?? false,
                appVersion: (obj["ver"] as? String) ?? "",
                hdr: (obj["hdr"] as? Bool) ?? false,
                lastSeen: Date()
            )
            if !ip.isEmpty {
                latest[id] = d
                changed = true
            }
        }
        if changed { publish() }
    }

    deinit {
        timer?.cancel()
        readSource?.cancel()
    }
}

// MARK: - 本机身份与发现应答

/// 本机身份（与 duocast-receiver 的 DeviceId / BuildDiscoveryJson 完全一致，保证 Windows 端看到的设备 ID 不变）
enum SelfIdentity {
    static func sysctlString(_ name: String) -> String {
        var size = 0
        if sysctlbyname(name, nil, &size, nil, 0) != 0 || size <= 0 { return "" }
        var buf = [CChar](repeating: 0, count: size + 1)
        if sysctlbyname(name, &buf, &size, nil, 0) != 0 { return "" }
        return String(cString: buf)
    }
    static var deviceId: String {
        var hw = sysctlString("IOPlatformUUID")
        if hw.isEmpty { hw = sysctlString("kern.uuid") }
        if hw.isEmpty { hw = "mac" }
        // 与 C++ 端一致：非标准 offset basis（末尾少 7）
        var h: UInt64 = 1469598103934665603
        for b in hw.utf8 { h ^= UInt64(b); h = h &* 1099511628211 }
        return String(format: "mac-%016llx", h)
    }
    static var hostName: String {
        var buf = [CChar](repeating: 0, count: 256)
        if gethostname(&buf, buf.count - 1) == 0 {
            let s = String(cString: buf)
            if !s.isEmpty { return s }
        }
        return ProcessInfo.processInfo.hostName
    }
    static var model: String { sysctlString("hw.model") }
    static var displayRefresh: Int {
        guard let m = CGDisplayCopyDisplayMode(CGMainDisplayID()) else { return 60 }
        let r = Int(m.refreshRate.rounded())
        return r > 0 ? r : 60
    }
    static func localIPv4() -> String {
        var prefer = "", fallback = ""
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return "127.0.0.1" }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count))
                let ip = String(cString: buf)
                if !ip.hasPrefix("127.") {
                    let name = cur.pointee.ifa_name.map { String(cString: $0) } ?? ""
                    if name == "en0" { prefer = ip; break }
                    if fallback.isEmpty { fallback = ip }
                }
            }
            p = cur.pointee.ifa_next
        }
        return !prefer.isEmpty ? prefer : (!fallback.isEmpty ? fallback : "127.0.0.1")
    }
    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
    static var hdrDisplayCapable = true
    static func json(busy: Bool) -> String {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        let w = Int(CGDisplayPixelsWide(CGMainDisplayID()))
        let h = Int(CGDisplayPixelsHigh(CGMainDisplayID()))
        let hdrOn = UserDefaults.standard.bool(forKey: "receiverHDR")
        return "{\"v\":1,\"app\":\"DuoCast Mac\",\"ver\":\"1.7\",\"id\":\"\(deviceId)\",\"name\":\"\(esc(hostName))\",\"model\":\"\(esc(model))\",\"ip\":\"\(localIPv4())\",\"port\":47777,\"discoverPort\":47779,\"width\":\(w),\"height\":\(h),\"refresh\":\(displayRefresh),\"monitors\":\(max(1, Int(count))),\"gpu\":\"Apple GPU\",\"hwdec\":true,\"busy\":\(busy ? "true" : "false"),\"hdr\":true,\"hdrEnabled\":\(hdrOn ? "true" : "false"),\"hdrDisplay\":\(hdrDisplayCapable ? "true" : "false"),\"hdrCodecs\":\"hevc-main10\",\"dv\":false}"
    }
}

/// 常驻 UDP 47779 发现应答器：无论是否正在投屏/接收，都回答 Windows 端的 "DCDQ1"，
/// 让 Windows 控制台随时能发现这台 Mac，并在连接时知道它是否正忙。
final class DiscoveryResponder {
    static let shared = DiscoveryResponder()
    var isBusy: (() -> Bool)?
    private let queue = DispatchQueue(label: "com.duocast.discovery.responder", qos: .utility)
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var started = false

    func start() {
        queue.async { [weak self] in self?.startLocked() }
    }

    private func startLocked() {
        guard !started else { return }
        let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard s >= 0 else { return }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = CFSwapInt16HostToBig(47779)
        addr.sin_addr.s_addr = INADDR_ANY
        let br = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        } }
        if br != 0 { close(s); return }
        _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL, 0) | O_NONBLOCK)
        fd = s
        started = true
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        src.setEventHandler { [weak self] in self?.drain() }
        src.setCancelHandler { close(s) }
        source = src
        src.resume()
    }

    private func drain() {
        guard fd >= 0 else { return }
        for _ in 0..<16 {
            var buf = [UInt8](repeating: 0, count: 512)
            var from = sockaddr_in()
            var fl = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { fp in
                fp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                    recvfrom(fd, &buf, buf.count, 0, sp, &fl)
                }
            }
            if n <= 0 { break }
            if n >= 5 && Data(buf.prefix(5)) == Data("DCDQ1".utf8) {
                let pkt = Array(("DCDR1" + SelfIdentity.json(busy: isBusy?() ?? false)).utf8)
                _ = withUnsafePointer(to: &from) { fp in
                    fp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                        sendto(fd, pkt, pkt.count, 0, sp, fl)
                    }
                }
            }
        }
    }
}

// MARK: - Controller

final class SenderController: ObservableObject {
    static let shared = SenderController()

    static let canvasPresets: [ResPreset] = [
        ResPreset(w: 2880, h: 1800),   // HiDPI 2× → 逻辑 1440×900（默认，接近 MacBook 的舒适比例）
        ResPreset(w: 2560, h: 1600),   // HiDPI 2× → 逻辑 1280×800
        ResPreset(w: 3200, h: 2000),   // HiDPI 2× → 逻辑 1600×1000
        ResPreset(w: 2560, h: 1440),   // HiDPI 2× → 逻辑 1280×720
        ResPreset(w: 1920, h: 1200),   // HiDPI 2× → 逻辑 960×600
        ResPreset(w: 3840, h: 2160),   // HiDPI 2× → 逻辑 1920×1080
        // 以下为自动适配新增项（只往后追加，保持旧索引兼容）
        ResPreset(w: 2880, h: 1620),   // 16:9 → HiDPI 逻辑 1440×810
        ResPreset(w: 3000, h: 2000),   // 3:2  → HiDPI 逻辑 1500×1000
        ResPreset(w: 3440, h: 1440),   // 21:9 → HiDPI 逻辑 1720×720
        ResPreset(w: 2560, h: 1920),   // 4:3  → HiDPI 逻辑 1280×960
    ]
    // 注意：索引顺序保持与旧版兼容（outIdx 存在 defaults 里），新增项只往后追加
    static let outPresets: [ResPreset] = [
        ResPreset(w: 1920, h: 1200),
        ResPreset(w: 2048, h: 1280),
        ResPreset(w: 2560, h: 1600),   // Windows 2K 屏 1:1（推荐）
        ResPreset(w: 1536, h: 960),
        ResPreset(w: 1280, h: 800),
        ResPreset(w: 2880, h: 1800),
    ]
    static let fpsPresets: [Int] = [60, 90, 120, 144]

    private let defaults = UserDefaults.standard

    // ---- 持久化设置 ----
    @Published var host: String = "192.168.3.41" { didSet { defaults.set(host, forKey: "host") } }
    @Published var port: String = "47777" { didSet { defaults.set(port, forKey: "port") } }
    @Published var useVirtual: Bool = true { didSet { defaults.set(useVirtual, forKey: "useVirtual") } }
    @Published var hidpi: Bool = false { didSet { defaults.set(hidpi, forKey: "hidpi") } }
    // HDR10 投屏：SCK 10-bit BT.2020/PQ 采集 + HEVC Main10；需 Apple Silicon + macOS 15+，默认关，不支持自动回退 SDR
    @Published var hdr: Bool = false { didSet { defaults.set(hdr, forKey: "hdr") } }
    static var hdrCapable: Bool {
        #if arch(arm64)
        if #available(macOS 15.0, *) { return true }
        #endif
        return false
    }
    @Published var canvasIdx: Int = 0 { didSet { defaults.set(canvasIdx, forKey: "canvasIdx") } }
    @Published var outIdx: Int = 0 { didSet { defaults.set(outIdx, forKey: "outIdx") } }
    @Published var fpsIdx: Int = 2 { didSet { defaults.set(fpsIdx, forKey: "fpsIdx") } }
    @Published var bitrate: Double = 40 { didSet { defaults.set(Int(bitrate), forKey: "bitrate") } }
    // 默认关：虚拟屏是 Mac 的真实扩展屏，鼠标/键盘由 macOS 原生处理（点击、拖动、滚动都直接生效），
    // 光标随画面一起采集到 Windows。转发键鼠到 Windows 本机只是可选附加功能。
    @Published var forwardInput: Bool = false { didSet { defaults.set(forwardInput, forKey: "forwardInput") } }
    // 自动适配：按配对/发现的接收端屏幕（分辨率、宽高比、刷新率、硬件解码能力）自动决定画布/推流分辨率/帧率/码率
    @Published var autoAdapt: Bool = true { didSet { defaults.set(autoAdapt, forKey: "autoAdapt") } }
    // 已配对的局域网设备（稳定 ID + 显示名）；发现列表里再次出现时自动更新 IP/端口，换网段/换 IP 也能连回来
    @Published var pairedDeviceID: String = "" { didSet { defaults.set(pairedDeviceID, forKey: "pairedDeviceID") } }
    @Published var pairedDeviceName: String = "" { didSet { defaults.set(pairedDeviceName, forKey: "pairedDeviceName") } }
    @Published var mode: AppMode = .send { didSet { defaults.set(mode.rawValue, forKey: "appMode") } }
    @Published var displayIdx: Int = 0 {
        didSet {
            if displays.indices.contains(displayIdx) {
                defaults.set(Int(displays[displayIdx].id), forKey: "displayID")
            }
        }
    }

    // ---- 运行时状态 ----
    @Published var displays: [DisplayInfo] = []
    @Published var devices: [DiscoveredDevice] = []
    @Published var autoOutRes: ResPreset? = nil
    @Published var running: Bool = false
    @Published var virtualActive: Bool = false
    @Published var statusText: String = "未启动"
    @Published var capFps: Int = 0
    @Published var encFps: Int = 0
    @Published var mbps: String = "0.0"
    @Published var logLines: [String] = []

    private var proc: Process?
    private var outPipe: Pipe?
    private var rxBuf = Data()
    private var closingVirtual = false
    private var discoveryBrowser: DiscoveryBrowser?
    // 上次配对设备的屏幕能力（离线时也能按它自动适配，下次启动不丢）
    private var lastDevW = 0
    private var lastDevH = 0
    private var lastDevRefresh = 0
    private var lastDevHwDec = true
    private var lastDevBusy = false

    private static let statusRegex = try! NSRegularExpression(
        pattern: #"采集\s+(\d+)\s+fps.*?编码\s+(\d+)\s+fps.*?发送\s+([\d.]+)\s+Mbps"#)

    private init() {
        loadDefaults()
        refreshDisplays()
        if autoAdapt && lastDevW > 0 && lastDevH > 0 {
            applyAutoAdapt(width: lastDevW, height: lastDevH, refresh: lastDevRefresh, hwDec: lastDevHwDec)
        }
        let browser = DiscoveryBrowser()
        browser.onUpdate = { [weak self] list in self?.handleDevices(list) }
        browser.start()
        discoveryBrowser = browser
        SelfIdentity.hdrDisplayCapable = NSScreen.screens.contains { $0.maximumExtendedDynamicRangeColorComponentValue > 1.01 }
        let responder = DiscoveryResponder.shared
        responder.isBusy = { [weak self] in (self?.running ?? false) || ReceiverController.shared.running }
        responder.start()
    }

    // MARK: settings helpers

    private func loadDefaults() {
        if let v = defaults.string(forKey: "host"), !v.isEmpty { host = v }
        if let v = defaults.string(forKey: "port"), !v.isEmpty { port = v }
        if let v = defaults.object(forKey: "useVirtual") as? Bool { useVirtual = v }
        if let v = defaults.object(forKey: "hidpi") as? Bool { hidpi = v }
        if let v = defaults.object(forKey: "hdr") as? Bool { hdr = v }
        if let v = defaults.object(forKey: "canvasIdx") as? Int, Self.canvasPresets.indices.contains(v) { canvasIdx = v }
        if let v = defaults.object(forKey: "outIdx") as? Int, Self.outPresets.indices.contains(v) { outIdx = v }
        if let v = defaults.object(forKey: "fpsIdx") as? Int, Self.fpsPresets.indices.contains(v) { fpsIdx = v }
        if let v = defaults.object(forKey: "bitrate") as? Int { bitrate = Double(min(100, max(10, v))) }
        if let v = defaults.object(forKey: "forwardInput") as? Bool { forwardInput = v }
        if let v = defaults.object(forKey: "autoAdapt") as? Bool { autoAdapt = v }
        pairedDeviceID = defaults.string(forKey: "pairedDeviceID") ?? ""
        pairedDeviceName = defaults.string(forKey: "pairedDeviceName") ?? ""
        if let v = defaults.string(forKey: "appMode"), let m = AppMode(rawValue: v) { mode = m }
        lastDevW = defaults.integer(forKey: "lastDevW")
        lastDevH = defaults.integer(forKey: "lastDevH")
        lastDevRefresh = defaults.integer(forKey: "lastDevRefresh")
        if defaults.object(forKey: "lastDevHwDec") != nil { lastDevHwDec = defaults.bool(forKey: "lastDevHwDec") }
    }

    var canvasRes: ResPreset { Self.canvasPresets[max(0, min(canvasIdx, Self.canvasPresets.count - 1))] }
    var outRes: ResPreset {
        if autoAdapt, let a = autoOutRes { return a }
        return Self.outPresets[max(0, min(outIdx, Self.outPresets.count - 1))]
    }
    var fpsValue: Int { Self.fpsPresets[max(0, min(fpsIdx, Self.fpsPresets.count - 1))] }

    var pairedDeviceOnline: DiscoveredDevice? {
        guard !pairedDeviceID.isEmpty else { return nil }
        return devices.first(where: { $0.id == pairedDeviceID })
    }

    var autoAdaptSummary: String {
        if let d = pairedDeviceOnline {
            let dec = d.hwDec ? "" : "（接收端无硬解，自动降码率）"
            return "已按 \(d.name) 的屏幕自动适配：\(d.screenLabel) → 推流 \(outRes.label) @ \(fpsValue)Hz · \(Int(bitrate)) Mbps · 画布 \(canvasRes.label)\(dec)"
        }
        if lastDevW > 0 && lastDevH > 0 {
            return "按上次配对设备屏幕 \(lastDevW)×\(lastDevH)@\(lastDevRefresh)Hz 自动适配：推流 \(outRes.label) @ \(fpsValue)Hz · \(Int(bitrate)) Mbps · 画布 \(canvasRes.label)"
        }
        return "等待发现接收端…发现后自动匹配画布 / 分辨率 / 帧率 / 码率（当前沿用现有参数）"
    }

    /// 按接收端真实屏幕能力计算最佳推流参数（纯函数，方便单测/复用）
    static func computeAdapt(width: Int, height: Int, refresh: Int, hwDec: Bool)
        -> (canvasIdx: Int, out: ResPreset, fps: Int, bitrate: Int) {
        let w = max(2, width), h = max(2, height)
        let aspect = Double(w) / Double(h)
        // 1) 画布：从“自动适配优先顺序”里挑宽高比最接近的，保证虚拟屏宽高比与接收端一致（不变形、不浪费像素）
        //    对应下方 canvasPresets 的索引：0=2880x1800(16:10), 9=2880x1620(16:9), 10=3000x2000(3:2), 11=3440x1440(21:9), 12=2560x1920(4:3)
        let preferred = [0, 9, 10, 11, 12]
        var bestCanvas = max(0, min(canvasPresets.count - 1, 0))
        var bestDiff = Double.greatestFiniteMagnitude
        for i in preferred where canvasPresets.indices.contains(i) {
            let p = canvasPresets[i]
            let diff = abs(Double(p.w) / Double(p.h) - aspect)
            if diff < bestDiff { bestDiff = diff; bestCanvas = i }
        }
        // 2) 推流分辨率：贴近接收端原生分辨率，但宽 ≤ 2560、总像素 ≤ 2560×1600（M1 Pro 编码甜点，防止 4K/带鱼屏压垮编码器）
        let maxPixels = 2560.0 * 1600.0
        let scale = min(1.0, 2560.0 / Double(w), (maxPixels / (Double(w) * Double(h))).squareRoot())
        func even(_ v: Int) -> Int { max(2, v - (v % 2)) }
        let outW = even(Int((Double(w) * scale).rounded()))
        let outH = even(Int((Double(h) * scale).rounded()))
        // 3) 帧率：跟随接收端刷新率，但最高 120Hz（与虚拟屏/编码器能力匹配），从预设档位里取不超过它的最大值
        let target = max(60, min(120, refresh > 0 ? refresh : 60))
        let fps = fpsPresets.filter { $0 <= target }.max() ?? 60
        // 4) 码率：按像素吞吐量估算（约 0.12 bit/pixel，2560×1600@120 ≈ 60 Mbps；1080p@60 ≈ 15 Mbps），
        //    接收端只能软解时再降 25%，避免卡顿
        let bpp = hwDec ? 0.12 : 0.09
        var mbps = Int(((Double(outW) * Double(outH) * Double(fps) * bpp / 1_000_000.0) / 5.0).rounded()) * 5
        mbps = min(80, max(15, mbps))
        return (bestCanvas, ResPreset(w: outW, h: outH), fps, mbps)
    }

    func applyAutoAdapt(width: Int, height: Int, refresh: Int, hwDec: Bool) {
        guard width > 0, height > 0 else { return }
        let r = Self.computeAdapt(width: width, height: height, refresh: refresh, hwDec: hwDec)
        autoOutRes = r.out
        if canvasIdx != r.canvasIdx { canvasIdx = r.canvasIdx }
        if let fi = Self.fpsPresets.firstIndex(of: r.fps), fpsIdx != fi { fpsIdx = fi }
        if Int(bitrate) != r.bitrate { bitrate = Double(r.bitrate) }
    }

    func reapplyAutoAdapt() {
        guard autoAdapt else { return }
        if let d = pairedDeviceOnline {
            applyAutoAdapt(width: d.width, height: d.height, refresh: d.refresh, hwDec: d.hwDec)
        } else if lastDevW > 0 && lastDevH > 0 {
            applyAutoAdapt(width: lastDevW, height: lastDevH, refresh: lastDevRefresh, hwDec: lastDevHwDec)
        }
    }

    // MARK: LAN discovery / pairing

    private func saveLastDevice(_ d: DiscoveredDevice) {
        guard d.width > 0, d.height > 0 else { return }
        lastDevW = d.width; lastDevH = d.height; lastDevRefresh = d.refresh; lastDevHwDec = d.hwDec; lastDevBusy = d.busy
        defaults.set(lastDevW, forKey: "lastDevW")
        defaults.set(lastDevH, forKey: "lastDevH")
        defaults.set(lastDevRefresh, forKey: "lastDevRefresh")
        defaults.set(lastDevHwDec, forKey: "lastDevHwDec")
    }

    private func handleDevices(_ list: [DiscoveredDevice]) {
        devices = list
        if let d = pairedDeviceOnline {
            // 已配对设备重新上线（可能换了 IP/端口）：自动更新连接目标，用户不用再管
            if !running {
                let ip = d.ip, port = String(d.port)
                if host != ip { host = ip }
                if self.port != port { self.port = port }
            }
            if pairedDeviceName != d.name { pairedDeviceName = d.name }
            let changed = d.width != lastDevW || d.height != lastDevH || d.refresh != lastDevRefresh || d.hwDec != lastDevHwDec
            if changed { saveLastDevice(d) }
            if autoAdapt && changed { applyAutoAdapt(width: d.width, height: d.height, refresh: d.refresh, hwDec: d.hwDec) }
        } else if !running && pairedDeviceID.isEmpty && lastDevW == 0 && list.count == 1 {
            // 首次使用（没有任何历史设备信息）且局域网里只有一台接收端：直接自动配对，开箱即用
            pair(with: list[0])
        }
    }

    func refreshDiscovery() {
        discoveryBrowser?.probeNow()
    }

    /// 选中某台发现的电脑并自动配对：填好 IP/端口、记住设备 ID、按它的屏幕自动适配参数
    func pair(with d: DiscoveredDevice) {
        guard !running else { appendLog("请先停止发送，再切换接收端"); return }
        if host != d.ip { host = d.ip }
        if port != String(d.port) { port = String(d.port) }
        pairedDeviceID = d.id
        pairedDeviceName = d.name
        saveLastDevice(d)
        if autoAdapt { applyAutoAdapt(width: d.width, height: d.height, refresh: d.refresh, hwDec: d.hwDec) }
        appendLog("✓ 已配对 \(d.name)（\(d.model)，\(d.screenLabel)，\(d.ip):\(d.port)）" + (autoAdapt ? "，已自动适配推流参数" : ""))
        if !running { statusText = "已选择 \(d.name)（\(d.ip):\(d.port)），点「启动发送」开始" }
    }

    func unpair() {
        guard !running else { appendLog("请先停止发送，再解除配对"); return }
        pairedDeviceID = ""
        pairedDeviceName = ""
        appendLog("已解除配对，可手动填写 IP/端口或重新选择设备")
    }

    /// 自动配对：优先配对上次记住的设备；否则选一台在线且空闲的；再否则选第一台在线的
    func autoPair() {
        guard !running else { appendLog("请先停止发送，再切换接收端"); return }
        guard !devices.isEmpty else {
            statusText = "未发现局域网内的 DuoCast 接收端"
            appendLog("未发现接收端：请确认 Windows 端已运行 DuoCast.exe，且两台电脑在同一局域网、Mac 允许了「本地网络」权限")
            return
        }
        if let p = devices.first(where: { $0.id == pairedDeviceID }) { pair(with: p); return }
        if let d = devices.first(where: { !$0.busy }) ?? devices.first { pair(with: d) }
    }

    /// 启动时等待局域网发现结果：已配对设备等它重新上线（最多约 2.5 秒）以拿最新 IP；
    /// 未配对时等最多 1 秒，若只发现一台就自动配对后再启动；等不到就用保存的 IP 兜底
    func autoStartAfterDiscovery() {
        autoStartAttempt(0)
    }

    private func autoStartAttempt(_ n: Int) {
        if running { return }
        if let d = pairedDeviceOnline {
            if host != d.ip { host = d.ip }
            if port != String(d.port) { port = String(d.port) }
            if autoAdapt { applyAutoAdapt(width: d.width, height: d.height, refresh: d.refresh, hwDec: d.hwDec) }
            start()
            return
        }
        if pairedDeviceID.isEmpty {
            if devices.count == 1 {
                pair(with: devices[0])
                start()
                return
            }
            if n >= 4 { start(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.autoStartAttempt(n + 1) }
            return
        }
        if n >= 10 { start(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.autoStartAttempt(n + 1) }
    }

    var currentDisplay: DisplayInfo? {
        if displays.indices.contains(displayIdx) { return displays[displayIdx] }
        return displays.first
    }

    /// 非虚拟屏模式：按所选显示器宽高比自动算推流分辨率（宽 1920，高取偶数）
    var autoRes: (Int, Int) {
        guard let d = currentDisplay, d.pixelW > 0 else { return (1920, 1200) }
        let w = 1920
        var h = Int((Double(w) * Double(d.pixelH) / Double(d.pixelW)).rounded())
        if h % 2 != 0 { h += 1 }
        return (w, h)
    }

    var autoResLabel: String { "\(autoRes.0) × \(autoRes.1)" }

    /// HiDPI 开启时的逻辑分辨率（界面实际使用的点尺寸，= 虚拟屏像素 / 2）
    var hidpiLogicalLabel: String { "\(canvasRes.w / 2) × \(canvasRes.h / 2)" }

    /// 勾上 HiDPI 时自动配一个合理的推流分辨率：不超过 2560×1600（M1 Pro 编码 ~90fps 的甜点）。
    /// 画布更大时（如 2880×1800 → 逻辑 1440×900）由采集端等比缩到 2560×1600 再编码：
    /// 逻辑工作区变大、文字清晰，编码负载与 2560×1600 画布一样。
    func autoMatchOutToCanvas() {
        let capW = 2560, capH = 1600
        let tw = min(canvasRes.w, capW), th = min(canvasRes.h, capH)
        if let i = Self.outPresets.firstIndex(where: { $0.w == tw && $0.h == th }) { outIdx = i; return }
        let aspect = Double(canvasRes.w) / Double(canvasRes.h)
        if let i = Self.outPresets.firstIndex(where: {
            abs(Double($0.w) / Double($0.h) - aspect) < 0.02 && $0.w <= capW && $0.h <= capH
        }) { outIdx = i }
    }

    // MARK: displays

    func refreshDisplays() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)

        var names: [CGDirectDisplayID: String] = [:]
        for s in NSScreen.screens {
            if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                names[n.uint32Value] = s.localizedName
            }
        }

        var list: [DisplayInfo] = []
        for i in 0..<Int(count) {
            let id = ids[i]
            let pw = Int(CGDisplayPixelsWide(id))
            let ph = Int(CGDisplayPixelsHigh(id))
            var rf: Double = 0
            if let m = CGDisplayCopyDisplayMode(id) { rf = m.refreshRate }
            let nm = names[id] ?? "显示器 \(id)"
            list.append(DisplayInfo(id: id, name: nm, pixelW: pw, pixelH: ph, refresh: rf, isMain: id == CGMainDisplayID()))
        }
        displays = list

        let saved = defaults.object(forKey: "displayID") as? Int
        if let saved = saved, let idx = list.firstIndex(where: { Int($0.id) == saved }) {
            displayIdx = idx
        } else if let idx = list.firstIndex(where: { $0.isMain }) {
            displayIdx = idx
        } else {
            displayIdx = 0
        }
    }

    // MARK: args / start / stop

    func buildArguments() -> [String] {
        var a: [String] = []
        a += ["--host", host.trimmingCharacters(in: .whitespacesAndNewlines)]
        a += ["--port", port.trimmingCharacters(in: .whitespacesAndNewlines)]
        a += ["--fps", "\(fpsValue)"]
        a += ["--bitrate", "\(Int(bitrate))"]
        if useVirtual {
            let c = canvasRes
            let o = outRes
            a += ["--canvas", "\(c.w)x\(c.h)"]
            a += ["--res", "\(o.w)x\(o.h)"]
            if hidpi { a.append("--hidpi") }
            if !forwardInput { a.append("--no-input") }
        } else {
            let r = autoRes
            let did = currentDisplay?.id ?? CGMainDisplayID()
            a += ["--display", "\(did)"]
            a += ["--res", "\(r.0)x\(r.1)"]
        }
        if hdr && Self.hdrCapable { a.append("--hdr") }
        return a
    }

    func start() {
        guard !running else { return }
        // 已配对设备若刚被重新发现（可能换了 IP），启动前用最新地址
        if let d = pairedDeviceOnline {
            if host != d.ip { host = d.ip }
            if port != String(d.port) { port = String(d.port) }
            if autoAdapt { applyAutoAdapt(width: d.width, height: d.height, refresh: d.refresh, hwDec: d.hwDec) }
        }
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            statusText = "失败：未选择接收端"
            appendLog("✗ 没有可用的接收端地址：请从局域网设备列表里选一台，或手动填写 Windows IP")
            return
        }
        guard let exe = Bundle.main.url(forResource: "duocast-sender", withExtension: nil)?.path else {
            statusText = "失败：App 包内找不到 duocast-sender"
            appendLog("✗ App 包内找不到 duocast-sender（Contents/Resources）")
            return
        }
        let args = buildArguments()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice

        rxBuf.removeAll()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            if data.isEmpty { return }
            DispatchQueue.main.async { self?.consume(data) }
        }
        p.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async { self?.processEnded(finished) }
        }
        do {
            try p.run()
        } catch {
            statusText = "启动失败：\(error.localizedDescription)"
            appendLog("✗ 启动失败：\(error.localizedDescription)")
            return
        }
        proc = p
        outPipe = pipe
        running = true
        capFps = 0
        encFps = 0
        mbps = "0.0"
        statusText = useVirtual ? "正在创建虚拟屏并连接…" : "正在连接…"
        closingVirtual = false
        virtualActive = false
        appendLog("▶︎ duocast-sender " + args.joined(separator: " "))
    }

    func stop() {
        guard let p = proc, p.isRunning else { return }
        if !closingVirtual { statusText = "正在停止…" }
        p.terminate()
        // 兜底：1.5 秒还没退出就 SIGKILL，确保虚拟屏（CGVirtualDisplay）一定被销毁、不会留在后台耗性能
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self = self, let pp = self.proc, pp.isRunning else { return }
            kill(pp.processIdentifier, SIGKILL)
        }
    }

    /// 一键关闭虚拟屏：结束发送端（虚拟显示器由发送端持有，进程退出即销毁）→ 停止采集 / 编码 / 虚拟屏渲染，
    /// 性能占用清零；App 窗口本身保留，不会残留后台进程。
    func closeVirtualDisplay() {
        guard running || virtualActive else { return }
        closingVirtual = true
        if running {
            statusText = "正在关闭虚拟屏…"
            appendLog("⏻ 一键关闭虚拟屏：结束发送端并移除 DuoCast Virtual Display")
            stop()
        } else {
            closingVirtual = false
            virtualActive = false
            refreshDisplays()
            statusText = "虚拟屏已关闭（性能占用已释放）"
        }
    }

    func clearLog() {
        logLines.removeAll()
    }

    /// App 退出时调用：确保子进程被带走
    func shutdown() {
        guard let p = proc else { return }
        p.terminationHandler = nil
        if p.isRunning { p.terminate() }
        let deadline = Date().addingTimeInterval(1.5)
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    private func processEnded(_ p: Process) {
        outPipe?.fileHandleForReading.readabilityHandler = nil
        outPipe = nil
        proc = nil
        running = false
        virtualActive = false
        capFps = 0
        encFps = 0
        mbps = "0.0"
        let code = p.terminationStatus
        if closingVirtual {
            closingVirtual = false
            statusText = "虚拟屏已关闭（发送端已退出，性能占用已释放）"
            refreshDisplays()
        } else if code == 0 {
            statusText = "已停止"
        } else if statusText.hasPrefix("失败") || statusText.hasPrefix("启动失败") || statusText.contains("权限") {
            // 保留失败原因
        } else {
            statusText = "已停止（退出码 \(code)）"
        }
        appendLog("■ 发送端已退出（退出码 \(code)）")
    }

    // MARK: output parsing

    private func consume(_ data: Data) {
        rxBuf.append(data)
        var start = rxBuf.startIndex
        var i = rxBuf.startIndex
        while i < rxBuf.endIndex {
            let b = rxBuf[i]
            if b == 0x0A || b == 0x0D {
                if i > start {
                    handleLine(String(decoding: rxBuf[start..<i], as: UTF8.self))
                }
                start = rxBuf.index(after: i)
            }
            i = rxBuf.index(after: i)
        }
        if start > rxBuf.startIndex {
            rxBuf.removeSubrange(rxBuf.startIndex..<start)
        }
    }

    private func handleLine(_ raw: String) {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { return }

        if line.contains("[状态]") {
            let ns = line as NSString
            if let m = SenderController.statusRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                if m.numberOfRanges >= 4 {
                    capFps = Int(ns.substring(with: m.range(at: 1))) ?? capFps
                    encFps = Int(ns.substring(with: m.range(at: 2))) ?? encFps
                    mbps = ns.substring(with: m.range(at: 3))
                }
            }
            if running && (statusText.hasPrefix("正在") || statusText.hasPrefix("已连接")) { statusText = "推流中" }
            return
        }

        appendLog(line)

        if line.contains("[+] 已连接") {
            statusText = "已连接，等待采集启动…"
        } else if line.contains("创建虚拟显示器") {
            virtualActive = true
            if running && !statusText.contains("已连接") { statusText = "正在创建虚拟屏并连接…" }
        } else if line.contains("[+] 采集已启动") {
            statusText = "推流中"
        } else if line.hasPrefix("[-]") {
            let msg = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            statusText = "失败：\(msg)"
        } else if line.contains("未获得「辅助功能」权限") || line.contains("CGEventTapCreate failed") {
            statusText = "运行中（未授权辅助功能：键鼠转发已禁用）"
        } else if line.hasPrefix("[!]") {
            let msg = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            statusText = "提示：\(msg)"
        }
    }

    private func appendLog(_ line: String) {
        if logLines.count > 300 { logLines.removeFirst(logLines.count - 300) }
        logLines.append(line)
    }
}

// MARK: - ReceiverController（Windows → Mac）

/// 控制系统自带的 duocast-receiver 子进程：启动后在后台等待 Windows 连接，不显示窗口；
/// 真正有 Windows 发送端连上时才全屏显示画面，按 Esc 退出。
final class ReceiverController: ObservableObject {
    static let shared = ReceiverController()

    @Published var running = false
    @Published var statusText = "未启动"
    @Published var decFps = 0
    @Published var mbps = "0.0"
    @Published var drops = 0
    @Published var logLines: [String] = []
    /// 接收画面显示方式：默认窗口化（不遮挡其他应用）；true 时全屏覆盖
    @Published var fullscreen: Bool = UserDefaults.standard.bool(forKey: "receiverFullscreen") {
        didSet { UserDefaults.standard.set(fullscreen, forKey: "receiverFullscreen") }
    }
    /// HDR10 显示（HEVC Main10 10-bit + EDR 上屏）：默认关；发送端未发 HDR 或关闭时自动按 SDR 显示
    @Published var hdr: Bool = UserDefaults.standard.bool(forKey: "receiverHDR") {
        didSet { UserDefaults.standard.set(hdr, forKey: "receiverHDR") }
    }

    private var proc: Process?
    private var outPipe: Pipe?
    private var rxBuf = Data()

    private static let statRegex = try! NSRegularExpression(
        pattern: #"stat: dec=\d+ fps=(\d+) mbps=([\d.]+).*?drops=(\d+)"#)

    private init() {}

    func start() {
        guard !running else { return }
        guard let exe = Bundle.main.url(forResource: "duocast-receiver", withExtension: nil)?.path else {
            statusText = "失败：App 包内找不到 duocast-receiver"
            appendLog("✗ App 包内找不到 duocast-receiver（Contents/Resources），请重新运行 build_app.sh")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        var args = ["--port", "47777", "--discover-port", "47779", "--no-discover"]
        args.append(fullscreen ? "--fullscreen" : "--windowed")
        if hdr { args.append("--hdr") }
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        rxBuf.removeAll()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            if data.isEmpty { return }
            DispatchQueue.main.async { self?.consume(data) }
        }
        p.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.outPipe?.fileHandleForReading.readabilityHandler = nil
                self.outPipe = nil
                self.proc = nil
                self.running = false
                self.decFps = 0
                self.mbps = "0.0"
                self.drops = 0
                let code = finished.terminationStatus
                if self.statusText.hasPrefix("失败") || self.statusText.hasPrefix("启动失败") {
                    // 保留失败原因
                } else {
                    self.statusText = code == 0 ? "已停止" : "已停止（退出码 \(code)）"
                }
                self.appendLog("■ 接收端已退出（退出码 \(code)）")
            }
        }
        do {
            try p.run()
        } catch {
            statusText = "启动失败：\(error.localizedDescription)"
            appendLog("✗ 启动失败：\(error.localizedDescription)")
            return
        }
        proc = p
        outPipe = pipe
        running = true
        decFps = 0
        mbps = "0.0"
        drops = 0
        statusText = "正在启动接收端…"
        appendLog("▶︎ duocast-receiver " + args.joined(separator: " "))
    }

    func stop() {
        guard let p = proc, p.isRunning else { return }
        statusText = "正在停止接收…"
        p.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self = self, let pp = self.proc, pp.isRunning else { return }
            kill(pp.processIdentifier, SIGKILL)
        }
    }

    func clearLog() {
        logLines.removeAll()
    }

    func shutdown() {
        guard let p = proc else { return }
        p.terminationHandler = nil
        if p.isRunning { p.terminate() }
        let deadline = Date().addingTimeInterval(1.5)
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    private func consume(_ data: Data) {
        rxBuf.append(data)
        var start = rxBuf.startIndex
        var i = rxBuf.startIndex
        while i < rxBuf.endIndex {
            let b = rxBuf[i]
            if b == 0x0A || b == 0x0D {
                if i > start { handleLine(String(decoding: rxBuf[start..<i], as: UTF8.self)) }
                start = rxBuf.index(after: i)
            }
            i = rxBuf.index(after: i)
        }
        if start > rxBuf.startIndex { rxBuf.removeSubrange(rxBuf.startIndex..<start) }
    }

    private func handleLine(_ raw: String) {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { return }
        appendLog(line)

        if line.contains("listening on port") {
            if running { statusText = "等待 Windows 连接…" }
            return
        }
        if line.contains("accepted ") {
            statusText = "Windows 已连接，等待画面…"
            return
        }
        if line.contains("CFG ") {
            statusText = "接收中"
            return
        }
        if line.contains("client disconnected") {
            statusText = running ? "等待 Windows 连接…" : statusText
            return
        }
        let ns = line as NSString
        if let m = ReceiverController.statRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
           m.numberOfRanges >= 4 {
            decFps = Int(ns.substring(with: m.range(at: 1))) ?? decFps
            mbps = ns.substring(with: m.range(at: 2))
            drops = Int(ns.substring(with: m.range(at: 3))) ?? drops
            if running { statusText = "接收中" }
        }
    }

    private func appendLog(_ line: String) {
        if logLines.count > 300 { logLines.removeFirst(logLines.count - 300) }
        logLines.append(line)
    }
}

// MARK: - AppDelegate

extension Notification.Name {
    static let duocastWillTerminate = Notification.Name("duocastWillTerminate")
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        SenderController.shared.shutdown()
        ReceiverController.shared.shutdown()
    }
}

// MARK: - UI

struct ContentView: View {
    @EnvironmentObject var c: SenderController
    @ObservedObject private var r = ReceiverController.shared
    @State private var didAutoStart = false
    @State private var permScreen = CGPreflightScreenCaptureAccess()
    @State private var permAx = CGPreflightPostEventAccess()
    @State private var showManualConnect = false

    private let labelWidth: CGFloat = 112
    private let githubURL = URL(string: "https://github.com/mixsad/DuoCast")!

    var body: some View {
        VStack(spacing: 0) {
            topArea
            Divider().overlay(Color.primary.opacity(0.06))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if c.mode == .send && (!permScreen || (c.forwardInput && !permAx)) { permissionBanner }
                    connectionCard
                    if c.mode == .send {
                        sourceCard
                        streamCard
                    } else {
                        receiveHelpCard
                    }
                    logCard
                }
                .padding(.horizontal, 24)
                .padding(.top, 16)
                .padding(.bottom, 22)
                .frame(maxWidth: 780)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.visible)
            footerBar
        }
        .background(
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                LinearGradient(
                    colors: [Color.accentColor.opacity(0.065), Color.clear],
                    startPoint: .top,
                    endPoint: .center
                )
            }
            .ignoresSafeArea()
        )
        .frame(minWidth: 720, idealWidth: 760, minHeight: 560, idealHeight: 780)
        .onAppear {
            if !didAutoStart {
                didAutoStart = true
                refreshPermissions()
                // 首次打开若屏幕录制未授权，主动向系统发起一次授权请求：
                // 系统会弹出「DuoCast 想要录制此电脑的屏幕」，同时把 DuoCast 注册进
                // 「系统设置 → 录屏与系统录音」列表（tccutil reset 之后列表里没有本 App，只能靠这里触发）。
                if !permScreen { _ = CGRequestScreenCaptureAccess() }
                if CommandLine.arguments.contains("--autostart") { c.autoStartAfterDiscovery() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissions()
        }
    }

    private func refreshPermissions() {
        permScreen = CGPreflightScreenCaptureAccess()
        permAx = CGPreflightPostEventAccess()
    }

    /// 主动请求「屏幕录制」权限：弹出系统授权框，并把 DuoCast 登记进「系统设置 → 录屏与系统录音」列表。
    private func requestScreenPermission() {
        _ = CGRequestScreenCaptureAccess()
        refreshPermissions()
    }

    /// 重置「屏幕录制」授权记录并立即重新向系统发起授权请求。
    /// 用于旧版 ad-hoc 签名（cdhash 每次重建都变）留下的失效记录：系统设置里开关是开的，但实际不生效。
    private func resetAndRequestScreenPermission() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", "ScreenCapture", Bundle.main.bundleIdentifier ?? "com.duocast.control"]
        try? p.run()
        p.waitUntilExit()
        _ = CGRequestScreenCaptureAccess()
        refreshPermissions()
    }

    /// 主动请求「辅助功能」权限：弹出系统授权提示，并把 DuoCast 登记进「辅助功能」列表。
    private func requestAxPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        refreshPermissions()
    }

    // MARK: - 通用外观

    private func cardContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 3)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.primary.opacity(0.11), Color.primary.opacity(0.045)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
    }

    private func sectionHeader(icon: String, title: String, subtitle: String? = nil) -> some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 30, height: 30)
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14.5, weight: .semibold))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func rowLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: labelWidth, alignment: .leading)
    }

    private func metricBlock(title: String, value: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.system(size: 16, weight: .semibold)).monospacedDigit()
                Text(unit).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private var metricDivider: some View {
        Color.clear
            .frame(width: 6, height: 1)
    }

    // MARK: - 顶部标题与实时状态

    private var topArea: some View {
        VStack(alignment: .leading, spacing: 14) {
            appHeader
            modePicker
            consoleCard
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
        .padding(.bottom, 14)
        .frame(maxWidth: 780)
        .frame(maxWidth: .infinity)
    }

    private var appHeader: some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor, Color.accentColor.opacity(0.72)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 42, height: 42)
                    .shadow(color: Color.accentColor.opacity(0.28), radius: 8, x: 0, y: 3)
                Image(systemName: "display.2")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text("DuoCast")
                        .font(.system(size: 23, weight: .bold))
                    Text("控制台")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.13)))
                    Text("v1.7")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                Text(c.mode == .send ? "Mac → Windows · 无线扩展屏，120Hz 低延迟" : "Windows → Mac · 无线投屏接收端")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Menu {
                Button("屏幕录制权限…") { openPrivacy("Privacy_ScreenCapture") }
                Button("辅助功能权限…") { openPrivacy("Privacy_Accessibility") }
                Divider()
                Button("重新检测权限") { refreshPermissions() }
                Button("重新打开 App") { relaunchSelf() }
            } label: {
                Label("权限与设置", systemImage: "gearshape")
                    .font(.system(size: 12, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("打开系统权限设置、重新检测权限或重新打开 App")
        }
    }

    private var modePicker: some View {
        HStack(spacing: 4) {
            modeTab(.send, icon: "rectangle.on.rectangle.angled", title: "投屏到 Windows", subtitle: "把 Mac 变成扩展副屏")
            modeTab(.receive, icon: "arrow.down.left.and.arrow.up.right", title: "接收 Windows 画面", subtitle: "把 Windows 投到这台 Mac")
        }
        .padding(4)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
        .disabled(c.running || r.running)
        .opacity((c.running || r.running) ? 0.6 : 1)
        .help("双向投屏：Mac → Windows 副屏，或接收 Windows → Mac 画面（切换前请先停止当前任务）")
    }

    private func modeTab(_ mode: AppMode, icon: String, title: String, subtitle: String) -> some View {
        let selected = c.mode == mode
        return Button {
            c.mode = mode
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(selected ? Color.white : Color.accentColor)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(selected ? Color.white : Color.primary)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(selected ? Color.white.opacity(0.78) : Color.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: selected
                                ? [Color.accentColor, Color.accentColor.opacity(0.76)]
                                : [Color.clear, Color.clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(selected ? "已选择" : "未选择")
    }

    @ViewBuilder private var consoleCard: some View {
        if c.mode == .send { sendConsoleCard } else { receiveConsoleCard }
    }

    private var statusDot: some View {
        ZStack {
            Circle()
                .fill((c.running || r.running) ? Color.green.opacity(0.18) : Color.secondary.opacity(0.12))
                .frame(width: 18, height: 18)
            Circle()
                .fill((c.running || r.running) ? Color.green : Color.secondary.opacity(0.6))
                .frame(width: 8, height: 8)
        }
    }

    private func consoleCardSurface<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 3)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.34), Color.primary.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
    }

    private var receiveConsoleCard: some View {
        consoleCardSurface {
            HStack(alignment: .center, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        statusDot
                        Text(r.running ? r.statusText : "接收未启动")
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if r.running {
                        HStack(spacing: 0) {
                            metricBlock(title: "解码", value: "\(r.decFps)", unit: "fps")
                            metricDivider
                            metricBlock(title: "接收", value: r.mbps, unit: "Mbps")
                            metricDivider
                            metricBlock(title: "丢帧", value: "\(r.drops)", unit: "帧")
                        }
                    } else {
                        Text("启动后在后台等待 Windows 投屏；连接后弹出显示窗口（默认窗口化，Esc 退出）")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 9) {
                    Toggle("HDR10 显示", isOn: $r.hdr)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .disabled(r.running)
                        .help("接收 HDR10（HEVC Main10 · 10-bit BT.2020/PQ）并按 EDR 高动态范围上屏；发送端为 SDR 时自动按 SDR 显示。关闭时 HDR 流会自动色调映射为 SDR。")
                    Picker("显示方式", selection: $r.fullscreen) {
                        Text("窗口").tag(false)
                        Text("全屏").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 122)
                    .disabled(r.running)
                    .help("显示方式：窗口（默认，不遮挡其他应用）或全屏；停止接收后可切换")

                    Button(action: { r.running ? r.stop() : r.start() }) {
                        Label(r.running ? "停止接收" : "启动接收", systemImage: r.running ? "stop.fill" : "play.fill")
                            .frame(minWidth: 88)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(r.running ? Color.red : Color.accentColor)
                    .keyboardShortcut(.return, modifiers: [.command])
                }
            }
        }
    }

    private var sendConsoleCard: some View {
        consoleCardSurface {
            HStack(alignment: .center, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        statusDot
                        Text(c.statusText)
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if c.running {
                        HStack(spacing: 0) {
                            metricBlock(title: "采集", value: "\(c.capFps)", unit: "fps")
                            metricDivider
                            metricBlock(title: "编码", value: "\(c.encFps)", unit: "fps")
                            metricDivider
                            metricBlock(title: "发送", value: c.mbps, unit: "Mbps")
                        }
                    } else {
                        Text("请先在 Windows 打开 DuoCast，并切到「接收 Mac 画面」")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Button(action: { c.running ? c.stop() : c.start() }) {
                        Label(c.running ? "停止发送" : "启动发送", systemImage: c.running ? "stop.fill" : "play.fill")
                            .frame(minWidth: 88)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(c.running ? Color.red : Color.accentColor)
                    .keyboardShortcut(.return, modifiers: [.command])

                    // 一键关闭虚拟屏：结束发送端 → 虚拟显示器（CGVirtualDisplay）随之销毁 → 采集 / 编码 / 虚拟屏渲染全部停下
                    Button(action: { c.closeVirtualDisplay() }) {
                        Label("一键关闭虚拟屏", systemImage: "display.slash")
                            .frame(minWidth: 104)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(!(c.virtualActive || (c.running && c.useVirtual)))
                    .help("立即结束发送端并移除 DuoCast Virtual Display：停止采集 / 编码 / 虚拟屏渲染，Mac 性能占用清零；App 窗口保留，可随时再启动")
                }
            }
        }
    }

    // MARK: - 权限提示

    @ViewBuilder private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !permScreen {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.orange.opacity(0.16))
                            .frame(width: 28, height: 28)
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.orange)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("屏幕录制权限未生效").font(.system(size: 13, weight: .semibold))
                        Text("点「重置授权并重新请求」，在系统弹窗里选择「打开系统设置」，开启「录屏与系统录音」中的 DuoCast 开关，再回到这里点「重新打开 App」。如果开关已经打开却仍提示未授权，通常是旧版签名留下的失效记录——本版已使用固定证书签名，重新授权一次后不再失效。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Button("重置授权并重新请求") { resetAndRequestScreenPermission() }
                            Button("打开设置") { openPrivacy("Privacy_ScreenCapture") }
                            Button("重新检测") { refreshPermissions() }
                            Button("重新打开 App") { relaunchSelf() }
                        }
                        .controlSize(.small)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.09)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.28), lineWidth: 1))
            }
            if c.forwardInput && !permAx {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.orange.opacity(0.12))
                            .frame(width: 28, height: 28)
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.orange)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("「辅助功能」未授权：键鼠转发不可用（不影响画面）").font(.system(size: 13, weight: .semibold))
                        Text("点「请求辅助功能权限」，在系统提示里打开「辅助功能」设置并打开 DuoCast 开关。若列表里已有旧的 DuoCast 记录，先点「−」删除。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Button("请求辅助功能权限") { requestAxPermission() }
                            Button("打开设置") { openPrivacy("Privacy_Accessibility") }
                        }
                        .controlSize(.small)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.09)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.28), lineWidth: 1))
            }
        }
    }

    private func relaunchSelf() {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1.5; open -n \"\(path)\""]
        try? p.run()
        NSApp.terminate(nil)
    }

    // MARK: - 连接

    private var deviceSummary: String {
        if c.devices.isEmpty {
            if !c.pairedDeviceID.isEmpty { return "已配对的「\(c.pairedDeviceName.isEmpty ? c.pairedDeviceID : c.pairedDeviceName)」离线，正在重新搜索…" }
            return c.mode == .receive ? "正在搜索同一 Wi-Fi 下的 Windows 发送端…" : "正在搜索同一 Wi-Fi 下的 Windows 接收端…"
        }
        return "发现 \(c.devices.count) 台 Windows 电脑 · 点选即可配对"
    }

    private var connectionCard: some View {
        cardContainer {
            VStack(alignment: .leading, spacing: 13) {
                HStack(alignment: .center, spacing: 10) {
                    sectionHeader(icon: "dot.radiowaves.left.and.right", title: "Windows 设备", subtitle: deviceSummary)
                    Spacer(minLength: 8)
                    Button("刷新") { c.refreshDiscovery() }
                        .controlSize(.small)
                    Button("自动配对") { c.autoPair() }
                        .controlSize(.small)
                        .disabled(c.running || c.devices.isEmpty)
                        .help("自动选择：优先上次配对的设备，否则选一台在线且空闲的电脑")
                }

                if !c.devices.isEmpty {
                    ScrollView {
                        VStack(spacing: 7) {
                            ForEach(c.devices) { d in
                                DeviceRow(device: d,
                                           selected: d.id == c.pairedDeviceID,
                                           disabled: c.running) { c.pair(with: d) }
                            }
                        }
                        .padding(.vertical, 1)
                    }
                    .frame(height: min(188, max(64, CGFloat(c.devices.count) * 66)))
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.accentColor.opacity(0.10))
                                .frame(width: 34, height: 34)
                            ProgressView().controlSize(.small)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.pairedDeviceID.isEmpty
                                 ? "正在搜索附近的 Windows 电脑…"
                                 : "「\(c.pairedDeviceName)」当前离线")
                                .font(.system(size: 12.5, weight: .medium))
                            Text(c.pairedDeviceID.isEmpty
                                 ? "请确认 Windows 已打开 DuoCast，且两台电脑连接同一 Wi-Fi"
                                 : "请确认 Windows 已打开 DuoCast；重新上线后会自动更新地址")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.primary.opacity(0.03))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
                    )
                }

                if !c.pairedDeviceID.isEmpty { pairedStatusRow }

                if c.mode == .send {
                Divider().overlay(Color.primary.opacity(0.06))

                DisclosureGroup(isExpanded: $showManualConnect) {
                    HStack(alignment: .bottom, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("IP 地址").font(.system(size: 11)).foregroundStyle(.secondary)
                            TextField("192.168.3.41", text: $c.host)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 180)
                                .disabled(c.running)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("端口").font(.system(size: 11)).foregroundStyle(.secondary)
                            TextField("47777", text: $c.port)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                                .disabled(c.running)
                        }
                        Spacer()
                    }
                    .padding(.top, 8)
                } label: {
                    Text("手动连接（IP / 端口）")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                }
            }
        }
    }

    private var pairedStatusRow: some View {
        let online = c.pairedDeviceOnline != nil
        return HStack(spacing: 8) {
            Image(systemName: online ? "link.circle.fill" : "link.circle")
                .foregroundStyle(online ? Color.green : Color.orange)
                .font(.system(size: 14))
            Text("已配对：\(c.pairedDeviceName.isEmpty ? c.pairedDeviceID : c.pairedDeviceName)")
                .font(.system(size: 12, weight: .medium))
            Text("·").font(.system(size: 11)).foregroundStyle(.tertiary)
            Text(online ? "上线时自动更新 IP / 端口" : "未发现，使用上次地址 \(c.host):\(c.port)")
                .font(.system(size: 11))
                .foregroundStyle(online ? Color.secondary : Color.orange)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("解除配对") { c.unpair() }
                .controlSize(.small)
                .disabled(c.running)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
    }

    // MARK: - 屏幕来源

    private var sourceCard: some View {
        cardContainer {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(icon: "rectangle.on.rectangle", title: "屏幕来源", subtitle: "选择要发送到 Windows 的画面")

                VStack(alignment: .leading, spacing: 3) {
                    Toggle("创建虚拟显示器（DuoCast Virtual Display）", isOn: $c.useVirtual)
                        .disabled(c.running)
                    Text("生成一块扩展桌面作为 Mac 的副屏，鼠标和键盘直接操作虚拟屏内容")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 20)
                }

                if c.useVirtual {
                    HStack(alignment: .center, spacing: 10) {
                        rowLabel("虚拟屏分辨率")
                        Picker("", selection: $c.canvasIdx) {
                            ForEach(0..<SenderController.canvasPresets.count, id: \.self) { i in
                                Text(SenderController.canvasPresets[i].label
                                     + (c.hidpi ? "  → 逻辑 \(SenderController.canvasPresets[i].w / 2)×\(SenderController.canvasPresets[i].h / 2)" : "")
                                     + (i == 0 ? "（推荐）" : "")).tag(i)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 300)
                        .disabled(c.running || c.autoAdapt)
                        .onChange(of: c.canvasIdx) { _, _ in if c.hidpi { c.autoMatchOutToCanvas() } }
                        Text(c.autoAdapt ? "已按接收端屏幕自动匹配" : "刷新率与下方「刷新率 / 帧率」一致")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Toggle("HiDPI 2× 渲染", isOn: $c.hidpi)
                            .disabled(c.running)
                            .onChange(of: c.hidpi) { _, on in if on { c.autoMatchOutToCanvas() } }
                        Text(c.hidpi
                             ? "逻辑工作区 \(c.hidpiLogicalLabel) · 按 \(c.canvasRes.label) 像素 2× 渲染，文字与图标更锐利"
                             : "将物理像素按 2× 渲染（逻辑分辨率减半），例如 2880×1800 → 1440×900，接近 Mac 视网膜屏观感")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 20)
                    }
                } else {
                    HStack(alignment: .center, spacing: 10) {
                        rowLabel("推送已有显示器")
                        Picker("", selection: $c.displayIdx) {
                            ForEach(c.displays.indices, id: \.self) { i in
                                Text(c.displays[i].label).tag(i)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 300)
                        .disabled(c.running)
                        Button("刷新列表") { c.refreshDisplays() }
                            .controlSize(.small)
                            .disabled(c.running)
                        Spacer(minLength: 0)
                    }
                    Text("不创建虚拟屏，直接把所选屏幕投到 Windows；此模式不转发键鼠，也不会改动 Mac 的显示器布局。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider().overlay(Color.primary.opacity(0.06))

                VStack(alignment: .leading, spacing: 3) {
                    Toggle("HDR10 投屏（HEVC Main10 · 10-bit BT.2020/PQ）", isOn: $c.hdr)
                        .disabled(c.running || !SenderController.hdrCapable)
                    Text(SenderController.hdrCapable
                         ? "提升亮部与高饱和色彩的动态范围；接收端也需开启 HDR 才能按 HDR 上屏，否则自动色调映射为 SDR。关闭时使用 SDR H.264（兼容性最好）。"
                         : "当前设备不支持 HDR10 采集（需 Apple Silicon 与 macOS 15 及以上），将保持 SDR H.264。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                }
            }
        }
    }

    // MARK: - 推流参数

    private var streamCard: some View {
        cardContainer {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(icon: "slider.horizontal.3", title: "推流参数", subtitle: "分辨率、帧率与码率")

                VStack(alignment: .leading, spacing: 3) {
                    Toggle("按接收端屏幕自动适配", isOn: $c.autoAdapt)
                        .disabled(c.running)
                        .onChange(of: c.autoAdapt) { _, on in if on { c.reapplyAutoAdapt() } }
                    Text("根据接收端屏幕自动选择画布、推流分辨率、帧率与码率")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 20)
                }

                if c.autoAdapt {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.top, 1)
                        Text(c.autoAdaptSummary)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.accentColor.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.16), lineWidth: 1)
                    )
                }

                if c.useVirtual {
                    HStack(alignment: .center, spacing: 10) {
                        rowLabel("推流分辨率")
                        if c.autoAdapt {
                            Text(c.outRes.label)
                                .font(.system(size: 13, weight: .medium))
                                .monospacedDigit()
                            Text("按接收端屏幕 \(c.pairedDeviceOnline?.screenLabel ?? "已配对设备") 自动匹配")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("", selection: $c.outIdx) {
                                ForEach(0..<SenderController.outPresets.count, id: \.self) { i in
                                    Text(SenderController.outPresets[i].label + (i == 2 ? "（16:10 · 推荐 · 2K 屏 1:1）" : "")).tag(i)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 260)
                            .disabled(c.running)
                            if c.hidpi && c.canvasRes.w > 2560 && c.outRes.w <= 2560 {
                                Text("采集端自动等比缩到 \(c.outRes.label) 编码（帧率不降，逻辑 \(c.hidpiLogicalLabel) 不变）")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            } else if c.hidpi && c.outRes.w != c.canvasRes.w {
                                Text("HiDPI：建议选 \(c.canvasRes.label)（与虚拟屏 1:1 最清晰）")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.orange)
                            } else {
                                Text("Windows 端会全屏放大显示")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                } else {
                    HStack(alignment: .center, spacing: 10) {
                        rowLabel("推流分辨率")
                        Text(c.autoResLabel)
                            .font(.system(size: 13, weight: .medium))
                            .monospacedDigit()
                        Text("按所选屏幕宽高比自动计算（宽 1920）")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                }

                HStack(alignment: .center, spacing: 10) {
                    rowLabel("刷新率 / 帧率")
                    Picker("", selection: $c.fpsIdx) {
                        ForEach(0..<SenderController.fpsPresets.count, id: \.self) { i in
                            Text("\(SenderController.fpsPresets[i]) Hz").tag(i)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .disabled(c.running || c.autoAdapt)
                    Text(c.useVirtual ? "虚拟屏刷新率、采集与编码帧率保持一致" : "采集与编码帧率")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }

                HStack(alignment: .center, spacing: 10) {
                    rowLabel("码率")
                    Slider(value: $c.bitrate, in: 10...100, step: 5)
                        .frame(width: 240)
                        .disabled(c.running || c.autoAdapt)
                    Text("\(Int(c.bitrate)) Mbps")
                        .font(.system(size: 13, weight: .medium))
                        .monospacedDigit()
                        .frame(width: 82, alignment: .leading)
                    if c.useVirtual && c.outRes.w >= 2560 {
                        Text("2560×1600@120 建议 60 Mbps 以上")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                Divider().overlay(Color.primary.opacity(0.06))

                VStack(alignment: .leading, spacing: 3) {
                    Toggle("转发键鼠到 Windows 本机", isOn: $c.forwardInput)
                        .disabled(c.running || !c.useVirtual)
                    Text("默认关闭：鼠标与键盘直接操作虚拟屏内容。仅当想用 Mac 键鼠控制 Windows 本机、且接收端不全屏遮挡时再开启。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                }
            }
        }
    }

    // MARK: - 接收帮助

    private var receiveHelpCard: some View {
        cardContainer {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(icon: "arrow.left.arrow.right", title: "接收 Windows 画面", subtitle: "三步开始接收")

                VStack(alignment: .leading, spacing: 10) {
                    stepRow("1", "点上方「启动接收」：Mac 在后台等待，不会抢占桌面或创建虚拟屏")
                    stepRow("2", "在 Windows 打开 DuoCast，顶部切到「投屏到 Mac」→ 选择这台 Mac → 点「开始投屏」")
                    stepRow("3", "Mac 自动弹出窗口显示 Windows 画面（默认窗口化，可拖动缩放；控制台可切到「全屏」）；按 Esc 退出接收")
                }

                Divider().overlay(Color.primary.opacity(0.06))

                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 1)
                    Text("本机 · \(SelfIdentity.hostName) · \(SelfIdentity.model) · \(SelfIdentity.localIPv4()) · ID \(SelfIdentity.deviceId)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.035))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
                )
            }
        }
    }

    private func stepRow(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text(n)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 19, height: 19)
                .background(Circle().fill(Color.accentColor.opacity(0.14)))
            Text(text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 日志

    private var logCard: some View {
        let lines = c.mode == .send ? c.logLines : r.logLines
        return cardContainer {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    sectionHeader(icon: "terminal", title: "运行日志", subtitle: "保留最近 300 行 · 可选中复制")
                    Spacer()
                    Button("清空") {
                        if c.mode == .send { c.clearLog() } else { r.clearLog() }
                    }
                    .controlSize(.small)
                    .disabled(lines.isEmpty)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        if lines.isEmpty {
                            VStack(spacing: 7) {
                                Image(systemName: "text.alignleft")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(.tertiary)
                                Text("运行后这里会显示实时日志")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 42)
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(lines.indices, id: \.self) { i in
                                    Text(lines[i])
                                        .font(.system(size: 11, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(i)
                                }
                            }
                            .padding(10)
                        }
                    }
                    .frame(height: 132)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(0.035))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                    )
                    .onChange(of: lines.count) { _, newCount in
                        if newCount > 0 {
                            withAnimation(nil) { proxy.scrollTo(newCount - 1, anchor: .bottom) }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 底部开源链接

    private var githubMarkImage: NSImage {
        let img = NSImage(named: "github_mark") ?? NSImage()
        img.isTemplate = true
        return img
    }

    private var footerBar: some View {
        VStack(spacing: 0) {
            Divider().overlay(Color.primary.opacity(0.06))
            HStack(spacing: 7) {
                Text("DuoCast 免费开源")
                    .foregroundStyle(.secondary)
                Text("·").foregroundStyle(.tertiary)
                Button {
                    NSWorkspace.shared.open(githubURL)
                } label: {
                    HStack(spacing: 4) {
                        Image(nsImage: githubMarkImage)
                            .renderingMode(.template)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 12, height: 12)
                        Text("在 GitHub 点 Star")
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("在浏览器中打开 GitHub 仓库：\(githubURL.absoluteString)")
                Text("·").foregroundStyle(.tertiary)
                Button {
                    NSWorkspace.shared.open(githubURL)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "heart")
                            .font(.system(size: 10.5, weight: .medium))
                        Text("支持开发")
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("在 GitHub 上 Star 或关注 DuoCast")
            }
            .font(.system(size: 11.5, weight: .medium))
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(0.018))
        }
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - DeviceRow

/// 发现列表里的一台接收端：支持悬停反馈、选中高亮与整行点击配对
struct DeviceRow: View {
    let device: DiscoveredDevice
    let selected: Bool
    let disabled: Bool
    let onSelect: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .center, spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: selected
                                    ? [Color.accentColor, Color.accentColor.opacity(0.72)]
                                    : [Color.accentColor.opacity(0.13), Color.accentColor.opacity(0.06)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 34, height: 34)
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(selected ? Color.white : Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(device.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        if device.hdr { badge("HDR10", color: .cyan) }
                        if !device.model.isEmpty && device.model != device.name {
                            badge(device.model, color: .secondary)
                        }
                        if device.busy { badge("使用中", color: .orange) }
                        if !device.hwDec { badge("软解回退", color: .secondary) }
                    }
                    Text(device.detailLine)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if selected {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15, weight: .semibold))
                        Text("已配对")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.accentColor)
                } else if hovering && !disabled {
                    HStack(spacing: 3) {
                        Text("配对")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(hovering ? 0.06 : 0.032))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.065),
                                  lineWidth: selected ? 1.2 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled && !selected ? 0.7 : 1)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(device.name)，\(device.model)，\(device.hdr ? "支持 HDR10，" : "")\(device.detailLine)")
        .accessibilityValue(selected ? "已配对" : "未配对")
        .help("点击选择并自动配对这台 Windows 电脑：记住设备并自动更新 IP / 端口；发送模式下还会按它的屏幕自动适配画布、分辨率、帧率和码率")
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
    }
}

// MARK: - App

@main
struct DuoCastApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var controller = SenderController.shared

    var body: some Scene {
        WindowGroup("DuoCast 控制台") {
            ContentView()
                .environmentObject(controller)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 760, height: 780)
    }
}