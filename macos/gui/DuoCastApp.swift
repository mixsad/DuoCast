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
import Metal
import CoreGraphics
import ApplicationServices
import Darwin
import Foundation
import SystemConfiguration

// MARK: - App language & version

let duocastVersion = "1.11.0"
let duocastRepoURL = URL(string: "https://github.com/mixsad/DuoCast")!
let duocastIssuesURL = URL(string: "https://github.com/mixsad/DuoCast/issues/new")!
let duocastLatestReleaseAPI = URL(string: "https://api.github.com/repos/mixsad/DuoCast/releases/latest")!

enum AppLanguage: String, CaseIterable {
    case zh
    case en

    var nativeName: String { self == .zh ? "简体中文" : "English" }
    var shortBadge: String { self == .zh ? "中" : "EN" }
}

final class LanguageStore: ObservableObject {
    static let shared = LanguageStore()

    @Published var language: AppLanguage {
        didSet { UserDefaults.standard.set(language.rawValue, forKey: "duocast.language") }
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: "duocast.language") ?? "zh"
        language = AppLanguage(rawValue: saved) ?? .zh
    }

    func t(_ zh: String, _ en: String) -> String {
        language == .en ? en : zh
    }
}

func L(_ zh: String, _ en: String) -> String {
    LanguageStore.shared.language == .en ? en : zh
}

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
    var linkWired: Bool = false
    var linkName: String = ""
    var lastSeen: Date

    var linkLabel: String {
        if linkWired { return linkName.isEmpty ? "有线" : "有线 · \(linkName)" }
        return "Wi-Fi"
    }
    var screenLabel: String {
        width > 0 && height > 0 ? "\(width)×\(height)@\(refresh)Hz" : "未知屏幕"
    }
    var detailLine: String {
        var parts: [String] = [linkWired ? (linkName.isEmpty ? "有线" : "有线 · \(linkName)") : "Wi-Fi", screenLabel]
        if !gpu.isEmpty { parts.append(gpu) }
        parts.append(ip)
        if monitors > 1 { parts.append("共 \(monitors) 块屏") }
        if !hwDec { parts.append("硬件解码不可用（自动软解）") }
        return parts.joined(separator: " · ")
    }

    func localizedDetailLine(_ language: AppLanguage) -> String {
        if language == .zh { return detailLine }
        var parts: [String] = [linkWired ? (linkName.isEmpty ? "Wired" : "Wired · \(linkName)") : "Wi-Fi",
                               width > 0 && height > 0 ? "\(width)×\(height)@\(refresh)Hz" : "Unknown display"]
        if !gpu.isEmpty { parts.append(gpu) }
        parts.append(ip)
        if monitors > 1 { parts.append("\(monitors) displays") }
        if !hwDec { parts.append("No hardware decode (software fallback)") }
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

    static func ipv4String(_ addr: in_addr) -> String {
        var a = addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a, &buf, socklen_t(buf.count))
        return String(cString: buf)
    }

    /// 判断网卡类型：Thunderbolt Bridge / USB 网卡 / 以太网都按有线处理，Wi-Fi 单独标记。
    static func classifyInterface(_ name: String) -> (wired: Bool, label: String) {
        if name.hasPrefix("bridge") {
            return (true, name == "bridge0" ? "Thunderbolt Bridge" : name)
        }
        let arr = SCNetworkInterfaceCopyAll()
        let n = CFArrayGetCount(arr)
        for idx in 0..<n {
            guard let raw = CFArrayGetValueAtIndex(arr, idx) else { continue }
            let iface = unsafeBitCast(raw, to: SCNetworkInterface.self)
            let bsd = (SCNetworkInterfaceGetBSDName(iface) as String?) ?? ""
            if bsd != name { continue }
            let type = (SCNetworkInterfaceGetInterfaceType(iface) as String?) ?? ""
            let disp = (SCNetworkInterfaceGetLocalizedDisplayName(iface) as String?) ?? ""
            if type == "IEEE80211" {
                return (false, disp.isEmpty ? "Wi-Fi" : disp)
            }
            if type == "Ethernet" || type == "Bridge" {
                return (true, disp.isEmpty ? name : disp)
            }
            if !disp.isEmpty { return (true, disp) }
        }
        if name.hasPrefix("ap") || name.hasPrefix("awdl") || name.hasPrefix("llw") {
            return (false, "Wi-Fi")
        }
        return (false, name.isEmpty ? "Wi-Fi" : name)
    }

    /// 按目标 IP 匹配本机同网段网卡：既用于识别有线/Wi-Fi，也用于给发送端指定出口网卡（--bind-ip）。
    static func localLink(forPeer peerIP: String) -> (ip: String, iface: String, wired: Bool, linkName: String)? {
        var peer = in_addr()
        guard inet_pton(AF_INET, peerIP, &peer) == 1 else { return nil }
        let peerHost = UInt32(bigEndian: peer.s_addr)
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }
        var best: (ip: String, iface: String, wired: Bool, linkName: String)? = nil
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  let msa = cur.pointee.ifa_netmask else { continue }
            let name = cur.pointee.ifa_name.map { String(cString: $0) } ?? ""
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw")
                || name.hasPrefix("anpi") || name.hasPrefix("ap") { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let mask = msa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let localHost = UInt32(bigEndian: addr.s_addr)
            let maskHost = UInt32(bigEndian: mask.s_addr)
            if (peerHost & maskHost) != (localHost & maskHost) { continue }
            let info = classifyInterface(name)
            let cand = (ip: ipv4String(addr), iface: name, wired: info.wired, linkName: info.label)
            if best == nil || (cand.wired && !(best?.wired ?? false)) {
                best = cand
                if cand.wired { break }
            }
        }
        return best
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
            guard !ip.isEmpty else { continue }
            let link = DiscoveryBrowser.localLink(forPeer: ip)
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
                linkWired: link?.wired ?? false,
                linkName: link?.linkName ?? "",
                lastSeen: Date()
            )
            // 同一台设备同时经 Wi-Fi 与有线应答时优先使用有线地址；
            // 不刷新旧有线条目的 lastSeen，拔线后 6 秒超时自然回落到 Wi-Fi。
            if let old = latest[id], old.linkWired, !d.linkWired { continue }
            latest[id] = d
            changed = true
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
    static let gpuName: String = {
        if let dev = MTLCreateSystemDefaultDevice(), !dev.name.isEmpty { return dev.name }
        #if arch(arm64)
        return "Apple GPU"
        #else
        return "GPU"
        #endif
    }()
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
    /// 按请求来源地址选路，返回本机实际会用于回复该请求的 IPv4（多网卡时可能是 Thunderbolt Bridge / USB 网卡）。
    static func localIPv4(routingTo peer: sockaddr_in) -> String {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        guard s >= 0 else { return localIPv4() }
        defer { close(s) }
        var dst = peer
        dst.sin_port = CFSwapInt16HostToBig(47779)
        let r = withUnsafePointer(to: &dst) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        } }
        guard r == 0 else { return localIPv4() }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let g = withUnsafeMutablePointer(to: &local) { lp in
            lp.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) }
        }
        guard g == 0 else { return localIPv4() }
        let ip = DiscoveryBrowser.ipv4String(local.sin_addr)
        return ip.isEmpty || ip == "0.0.0.0" ? localIPv4() : ip
    }
    /// 列出本机所有非回环 IPv4 及网卡类型，方便在设置页确认有线/无线地址。
    static func networkSummary() -> String {
        var items: [String] = []
        var seen = Set<String>()
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return localIPv4() }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = cur.pointee.ifa_name.map { String(cString: $0) } ?? ""
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw")
                || name.hasPrefix("anpi") || name.hasPrefix("ap") { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let ip = DiscoveryBrowser.ipv4String(addr)
            if ip.isEmpty || ip.hasPrefix("127.") || seen.contains(ip) { continue }
            seen.insert(ip)
            let info = DiscoveryBrowser.classifyInterface(name)
            items.append("\(ip)（\(info.label)）")
        }
        return items.isEmpty ? localIPv4() : items.joined(separator: " · ")
    }
    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
    static var hdrDisplayCapable = true
    static func json(busy: Bool, ip: String? = nil) -> String {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        let w = Int(CGDisplayPixelsWide(CGMainDisplayID()))
        let h = Int(CGDisplayPixelsHigh(CGMainDisplayID()))
        let hdrOn = UserDefaults.standard.bool(forKey: "receiverHDR")
        let advertiseIP = ip ?? localIPv4()
        return "{\"v\":1,\"app\":\"DuoCast Mac\",\"ver\":\"\(duocastVersion)\",\"id\":\"\(deviceId)\",\"name\":\"\(esc(hostName))\",\"model\":\"\(esc(model))\",\"ip\":\"\(esc(advertiseIP))\",\"port\":47777,\"discoverPort\":47779,\"width\":\(w),\"height\":\(h),\"refresh\":\(displayRefresh),\"monitors\":\(max(1, Int(count))),\"gpu\":\"\(esc(gpuName))\",\"hwdec\":true,\"busy\":\(busy ? "true" : "false"),\"hdr\":true,\"hdrEnabled\":\(hdrOn ? "true" : "false"),\"hdrDisplay\":\(hdrDisplayCapable ? "true" : "false"),\"hdrCodecs\":\"hevc-main10\",\"dv\":false}"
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
                let replyIP = SelfIdentity.localIPv4(routingTo: from)
                let pkt = Array(("DCDR1" + SelfIdentity.json(busy: isBusy?() ?? false, ip: replyIP)).utf8)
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

    var autoAdaptSummaryEN: String {
        if let d = pairedDeviceOnline {
            let dec = d.hwDec ? "" : " (no receiver hardware decode — bitrate reduced)"
            return "Auto-matched to \(d.name): \(d.width > 0 ? "\(d.width)×\(d.height)@\(d.refresh)Hz" : "display") → stream \(outRes.label) @ \(fpsValue)Hz · \(Int(bitrate)) Mbps · canvas \(canvasRes.label)\(dec)"
        }
        if lastDevW > 0 && lastDevH > 0 {
            return "Auto-matched to last paired display \(lastDevW)×\(lastDevH)@\(lastDevRefresh)Hz: stream \(outRes.label) @ \(fpsValue)Hz · \(Int(bitrate)) Mbps · canvas \(canvasRes.label)"
        }
        return "Waiting for a receiver… canvas, resolution, frame rate and bitrate will be matched automatically (current values are kept for now)"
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
        let linkDesc = d.linkWired ? "有线\(d.linkName.isEmpty ? "" : " · \(d.linkName)")" : "Wi-Fi"
        appendLog("✓ 已配对 \(d.name)（\(d.model)，\(linkDesc)，\(d.screenLabel)，\(d.ip):\(d.port)）" + (autoAdapt ? "，已自动适配推流参数" : ""))
        if !running { statusText = "已选择 \(d.name)（\(d.ip):\(d.port)，\(linkDesc)），点「启动发送」开始" }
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
            appendLog("未发现接收端：请确认 Windows 端已运行 DuoCast.exe，且两台电脑在同一局域网（Wi-Fi / 有线）、Mac 允许了「本地网络」权限")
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
        let targetHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        a += ["--host", targetHost]
        a += ["--port", port.trimmingCharacters(in: .whitespacesAndNewlines)]
        // 自动选择通往接收端的本机网卡：双网卡（Wi-Fi + 雷电桥/USB 网卡）时避免系统误走 Wi-Fi。
        if let link = DiscoveryBrowser.localLink(forPeer: targetHost) {
            a += ["--bind-ip", link.ip]
        }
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
    @StateObject private var lang = LanguageStore.shared
    @State private var didAutoStart = false
    @State private var permScreen = CGPreflightScreenCaptureAccess()
    @State private var permAx = CGPreflightPostEventAccess()
    @State private var showManualConnect = false
    @State private var showSettings = false

    private let labelWidth: CGFloat = 112
    private let githubURL = duocastRepoURL

    var body: some View {
        ZStack {
            mainConsole
                .opacity(showSettings ? 0 : 1)
                .scaleEffect(showSettings ? 0.985 : 1)
                .allowsHitTesting(!showSettings)

            if showSettings {
                SettingsView(onClose: {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { showSettings = false }
                })
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .transition(.asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .trailing).combined(with: .opacity)
                ))
            }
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
        .animation(.spring(response: 0.44, dampingFraction: 0.86), value: showSettings)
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

    private var mainConsole: some View {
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
    }

    private func localizedStatus(_ raw: String, receiver: Bool = false) -> String {
        guard lang.language == .en else { return raw }
        if raw == "未启动" { return receiver ? "Receiver is idle" : "Not started" }
        if raw == "已停止" { return "Stopped" }
        if raw.hasPrefix("已停止（退出码 ") && raw.hasSuffix("）") {
            let code = raw.replacingOccurrences(of: "已停止（退出码 ", with: "").replacingOccurrences(of: "）", with: "")
            return "Stopped (exit code \(code))"
        }
        if raw.hasPrefix("启动失败：") { return "Launch failed: " + String(raw.dropFirst(5)) }
        if raw.hasPrefix("失败：") { return "Failed: " + String(raw.dropFirst(3)) }
        if raw.hasPrefix("提示：") { return "Notice: " + String(raw.dropFirst(3)) }
        if raw.hasPrefix("已选择 ") {
            return raw.replacingOccurrences(of: "已选择 ", with: "Selected ")
                .replacingOccurrences(of: "（", with: " (")
                .replacingOccurrences(of: "），点「启动发送」开始", with: ") — click Start Sending")
        }
        let table: [String: String] = [
            "未发现局域网内的 DuoCast 接收端": "No DuoCast receiver found on the local network",
            "正在创建虚拟屏并连接…": "Creating virtual display and connecting…",
            "正在连接…": "Connecting…",
            "正在停止…": "Stopping…",
            "正在关闭虚拟屏…": "Closing virtual display…",
            "虚拟屏已关闭（性能占用已释放）": "Virtual display closed (resources released)",
            "虚拟屏已关闭（发送端已退出，性能占用已释放）": "Virtual display closed (sender exited, resources released)",
            "已连接，等待采集启动…": "Connected — waiting for capture to start…",
            "推流中": "Streaming",
            "运行中（未授权辅助功能：键鼠转发已禁用）": "Running (Accessibility not granted: input forwarding disabled)",
            "正在启动接收端…": "Starting receiver…",
            "正在停止接收…": "Stopping receiver…",
            "等待 Windows 连接…": "Waiting for Windows…",
            "Windows 已连接，等待画面…": "Windows connected — waiting for video…",
            "接收中": "Receiving"
        ]
        return table[raw] ?? raw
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
            BrandIcon(size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text("DuoCast")
                        .font(.system(size: 23, weight: .bold))
                    Text(lang.t("控制台", "Console"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.13)))
                    Text("v\(duocastVersion)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                Text(c.mode == .send
                     ? lang.t("Mac → Windows · 扩展屏，120Hz 低延迟", "Mac → Windows · extended display, 120 Hz, low latency")
                     : lang.t("Windows → Mac · 投屏接收端（Wi-Fi / 有线）", "Windows → Mac · display receiver (Wi-Fi / wired)"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Menu {
                Button(lang.t("屏幕录制权限…", "Screen Recording permissions…")) { openPrivacy("Privacy_ScreenCapture") }
                Button(lang.t("辅助功能权限…", "Accessibility permissions…")) { openPrivacy("Privacy_Accessibility") }
                Divider()
                Button(lang.t("重新检测权限", "Recheck permissions")) { refreshPermissions() }
                Button(lang.t("重新打开 App", "Relaunch App")) { relaunchSelf() }
            } label: {
                Label(lang.t("权限", "Permissions"), systemImage: "checkmark.shield")
                    .font(.system(size: 12, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(lang.t("打开系统权限设置、重新检测权限或重新打开 App",
                         "Open system privacy settings, recheck permissions, or relaunch the app"))

            Button {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.84)) { showSettings = true }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(lang.t("设置", "Settings"))
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(Color.primary.opacity(0.88))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
            }
            .buttonStyle(MotionButtonStyle())
            .help(lang.t("打开设置：界面语言、软件更新与支持作者", "Open Settings: language, updates and support"))
        }
    }

    private var modePicker: some View {
        HStack(spacing: 4) {
            modeTab(.send, icon: "rectangle.on.rectangle.angled",
                    title: lang.t("投屏到 Windows", "Cast to Windows"),
                    subtitle: lang.t("把 Mac 变成扩展副屏", "Use a Windows laptop as a second screen"))
            modeTab(.receive, icon: "arrow.down.left.and.arrow.up.right",
                    title: lang.t("接收 Windows 画面", "Receive from Windows"),
                    subtitle: lang.t("把 Windows 投到这台 Mac", "Show a Windows PC on this Mac"))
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
        .help(lang.t("双向投屏：Mac → Windows 副屏，或接收 Windows → Mac 画面（切换前请先停止当前任务）",
                     "Bidirectional casting: Mac → Windows second screen, or receive Windows → Mac (stop the current session before switching)"))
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
        .accessibilityValue(selected ? lang.t("已选择", "Selected") : lang.t("未选择", "Not selected"))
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
                        Text(r.running ? localizedStatus(r.statusText, receiver: true) : lang.t("接收未启动", "Receiver is idle"))
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if r.running {
                        HStack(spacing: 0) {
                            metricBlock(title: lang.t("解码", "Decode"), value: "\(r.decFps)", unit: "fps")
                            metricDivider
                            metricBlock(title: lang.t("接收", "Receive"), value: r.mbps, unit: "Mbps")
                            metricDivider
                            metricBlock(title: lang.t("丢帧", "Drops"), value: "\(r.drops)", unit: lang.t("帧", "frames"))
                        }
                    } else {
                        Text(lang.t("启动后在后台等待 Windows 投屏；连接后弹出显示窗口（默认窗口化，Esc 退出）",
                                    "Waits in the background for a Windows sender; when connected it opens a display window (windowed by default, Esc to exit)"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 9) {
                    Toggle(lang.t("HDR10 显示", "HDR10 Display"), isOn: $r.hdr)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .disabled(r.running)
                        .help(lang.t("接收 HDR10（HEVC Main10 · 10-bit BT.2020/PQ）并按 EDR 高动态范围上屏；发送端为 SDR 时自动按 SDR 显示。关闭时 HDR 流会自动色调映射为 SDR。",
                                     "Receive HDR10 (HEVC Main10 · 10-bit BT.2020/PQ) and present it with EDR; SDR sources are shown as SDR automatically. When off, HDR streams are tone-mapped to SDR."))
                    Picker(lang.t("显示方式", "Display Mode"), selection: $r.fullscreen) {
                        Text(lang.t("窗口", "Window")).tag(false)
                        Text(lang.t("全屏", "Full Screen")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 122)
                    .disabled(r.running)
                    .help(lang.t("显示方式：窗口（默认，不遮挡其他应用）或全屏；停止接收后可切换",
                                 "Display mode: Window (default, does not cover other apps) or Full Screen; switch after stopping the receiver"))

                    Button(action: { r.running ? r.stop() : r.start() }) {
                        Label(r.running ? lang.t("停止接收", "Stop Receiving") : lang.t("启动接收", "Start Receiving"),
                              systemImage: r.running ? "stop.fill" : "play.fill")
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
                        Text(localizedStatus(c.statusText))
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if c.running {
                        HStack(spacing: 0) {
                            metricBlock(title: lang.t("采集", "Capture"), value: "\(c.capFps)", unit: "fps")
                            metricDivider
                            metricBlock(title: lang.t("编码", "Encode"), value: "\(c.encFps)", unit: "fps")
                            metricDivider
                            metricBlock(title: lang.t("发送", "Send"), value: c.mbps, unit: "Mbps")
                        }
                    } else {
                        Text(lang.t("请先在 Windows 打开 DuoCast，并切到「接收 Mac 画面」",
                                    "On Windows, open DuoCast and switch to “Receive Mac” first"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Button(action: { c.running ? c.stop() : c.start() }) {
                        Label(c.running ? lang.t("停止发送", "Stop Sending") : lang.t("启动发送", "Start Sending"),
                              systemImage: c.running ? "stop.fill" : "play.fill")
                            .frame(minWidth: 88)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(c.running ? Color.red : Color.accentColor)
                    .keyboardShortcut(.return, modifiers: [.command])

                    // 一键关闭虚拟屏：结束发送端 → 虚拟显示器（CGVirtualDisplay）随之销毁 → 采集 / 编码 / 虚拟屏渲染全部停下
                    Button(action: { c.closeVirtualDisplay() }) {
                        Label(lang.t("一键关闭虚拟屏", "Close Virtual Display"), systemImage: "display.slash")
                            .frame(minWidth: 104)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(!(c.virtualActive || (c.running && c.useVirtual)))
                    .help(lang.t("立即结束发送端并移除 DuoCast Virtual Display：停止采集 / 编码 / 虚拟屏渲染，Mac 性能占用清零；App 窗口保留，可随时再启动",
                                 "End the sender and remove the DuoCast Virtual Display immediately: capture, encoding and virtual-display rendering stop and resource usage drops to zero. The app stays open so you can start again anytime."))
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
                        Text(lang.t("屏幕录制权限未生效", "Screen Recording permission is not active"))
                            .font(.system(size: 13, weight: .semibold))
                        Text(lang.t("点「重置授权并重新请求」，在系统弹窗里选择「打开系统设置」，开启「录屏与系统录音」中的 DuoCast 开关，再回到这里点「重新打开 App」。如果开关已经打开却仍提示未授权，通常是旧版签名留下的失效记录——本版已使用固定证书签名，重新授权一次后不再失效。",
                                    "Click “Reset & Request Again”, choose “Open System Settings” in the system prompt, enable DuoCast under Screen & System Audio Recording, then come back and click “Relaunch App”. If the switch is already on but access is still denied, it is usually a stale record from an older ad-hoc signature — this build uses a fixed signing certificate, so it will stay valid after granting access once."))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Button(lang.t("重置授权并重新请求", "Reset & Request Again")) { resetAndRequestScreenPermission() }
                            Button(lang.t("打开设置", "Open Settings")) { openPrivacy("Privacy_ScreenCapture") }
                            Button(lang.t("重新检测", "Recheck")) { refreshPermissions() }
                            Button(lang.t("重新打开 App", "Relaunch App")) { relaunchSelf() }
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
                        Text(lang.t("「辅助功能」未授权：键鼠转发不可用（不影响画面）", "Accessibility is not granted: input forwarding is unavailable (video is unaffected)"))
                            .font(.system(size: 13, weight: .semibold))
                        Text(lang.t("点「请求辅助功能权限」，在系统提示里打开「辅助功能」设置并打开 DuoCast 开关。若列表里已有旧的 DuoCast 记录，先点「−」删除。",
                                    "Click “Request Accessibility Permission”, open Accessibility settings from the system prompt and enable DuoCast. If an older DuoCast entry already exists in the list, remove it with “−” first."))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Button(lang.t("请求辅助功能权限", "Request Accessibility Permission")) { requestAxPermission() }
                            Button(lang.t("打开设置", "Open Settings")) { openPrivacy("Privacy_Accessibility") }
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
            if !c.pairedDeviceID.isEmpty {
                let name = c.pairedDeviceName.isEmpty ? c.pairedDeviceID : c.pairedDeviceName
                return lang.t("已配对的「\(name)」离线，正在重新搜索…", "Paired “\(name)” is offline — searching again…")
            }
            return c.mode == .receive
                ? lang.t("正在搜索局域网（Wi-Fi / 有线）内的 Windows 发送端…", "Searching for a Windows sender on Wi-Fi / wired LAN…")
                : lang.t("正在搜索局域网（Wi-Fi / 有线）内的 Windows 接收端…", "Searching for a Windows receiver on Wi-Fi / wired LAN…")
        }
        let n = c.devices.count
        return lang.t("发现 \(n) 台 Windows 电脑 · 点选即可配对", "\(n) Windows computer\(n == 1 ? "" : "s") found · click to pair")
    }

    private var connectionCard: some View {
        cardContainer {
            VStack(alignment: .leading, spacing: 13) {
                HStack(alignment: .center, spacing: 10) {
                    sectionHeader(icon: "dot.radiowaves.left.and.right",
                                  title: lang.t("Windows 设备", "Windows Devices"),
                                  subtitle: deviceSummary)
                    Spacer(minLength: 8)
                    Button(lang.t("刷新", "Refresh")) { c.refreshDiscovery() }
                        .controlSize(.small)
                    Button(lang.t("自动配对", "Auto-pair")) { c.autoPair() }
                        .controlSize(.small)
                        .disabled(c.running || c.devices.isEmpty)
                        .help(lang.t("自动选择：优先上次配对的设备，否则选一台在线且空闲的电脑",
                                     "Auto-select: prefer the last paired device, otherwise pick an online idle computer"))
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
                                 ? lang.t("正在搜索附近的 Windows 电脑…", "Looking for Windows computers nearby…")
                                 : lang.t("「\(c.pairedDeviceName)」当前离线", "“\(c.pairedDeviceName)” is offline"))
                                .font(.system(size: 12.5, weight: .medium))
                            Text(c.pairedDeviceID.isEmpty
                                 ? lang.t("请确认 Windows 已打开 DuoCast，且两台电脑连接同一 Wi-Fi 或有线网络（Thunderbolt Bridge / USB 网卡）", "Make sure DuoCast is open on Windows and both computers share Wi-Fi or a wired link (Thunderbolt Bridge / USB Ethernet)")
                                 : lang.t("请确认 Windows 已打开 DuoCast；重新上线后会自动更新地址", "Make sure DuoCast is open on Windows; the address will update automatically when it returns"))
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
                            Text(lang.t("IP 地址", "IP Address")).font(.system(size: 11)).foregroundStyle(.secondary)
                            TextField("192.168.3.41", text: $c.host)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 180)
                                .disabled(c.running)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(lang.t("端口", "Port")).font(.system(size: 11)).foregroundStyle(.secondary)
                            TextField("47777", text: $c.port)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                                .disabled(c.running)
                        }
                        Spacer()
                    }
                    .padding(.top, 8)
                } label: {
                    Text(lang.t("手动连接（IP / 端口）", "Manual connection (IP / port)"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                }
            }
        }
    }

    private var pairedStatusRow: some View {
        let online = c.pairedDeviceOnline != nil
        let name = c.pairedDeviceName.isEmpty ? c.pairedDeviceID : c.pairedDeviceName
        return HStack(spacing: 8) {
            Image(systemName: online ? "link.circle.fill" : "link.circle")
                .foregroundStyle(online ? Color.green : Color.orange)
                .font(.system(size: 14))
            Text(lang.t("已配对：\(name)", "Paired: \(name)"))
                .font(.system(size: 12, weight: .medium))
            Text("·").font(.system(size: 11)).foregroundStyle(.tertiary)
            Text(online
                 ? lang.t("上线时自动更新 IP / 端口", "IP / port update automatically when online")
                 : lang.t("未发现，使用上次地址 \(c.host):\(c.port)", "Not found — using last address \(c.host):\(c.port)"))
                .font(.system(size: 11))
                .foregroundStyle(online ? Color.secondary : Color.orange)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button(lang.t("解除配对", "Unpair")) { c.unpair() }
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
                sectionHeader(icon: "rectangle.on.rectangle",
                              title: lang.t("屏幕来源", "Screen Source"),
                              subtitle: lang.t("选择要发送到 Windows 的画面", "Choose what to send to Windows"))

                VStack(alignment: .leading, spacing: 3) {
                    Toggle(lang.t("创建虚拟显示器（DuoCast Virtual Display）", "Create virtual display (DuoCast Virtual Display)"), isOn: $c.useVirtual)
                        .disabled(c.running)
                    Text(lang.t("生成一块扩展桌面作为 Mac 的副屏，鼠标和键盘直接操作虚拟屏内容",
                                "Create an extended desktop as a Mac second screen; mouse and keyboard operate directly inside it"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 20)
                }

                if c.useVirtual {
                    HStack(alignment: .center, spacing: 10) {
                        rowLabel(lang.t("虚拟屏分辨率", "Virtual resolution"))
                        Picker("", selection: $c.canvasIdx) {
                            ForEach(0..<SenderController.canvasPresets.count, id: \.self) { i in
                                Text(SenderController.canvasPresets[i].label
                                     + (c.hidpi ? lang.t("  → 逻辑 \(SenderController.canvasPresets[i].w / 2)×\(SenderController.canvasPresets[i].h / 2)", "  → logical \(SenderController.canvasPresets[i].w / 2)×\(SenderController.canvasPresets[i].h / 2)") : "")
                                     + (i == 0 ? lang.t("（推荐）", " (Best)") : "")).tag(i)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 340)
                        .disabled(c.running || c.autoAdapt)
                        .onChange(of: c.canvasIdx) { _, _ in if c.hidpi { c.autoMatchOutToCanvas() } }
                        Text(c.autoAdapt
                             ? lang.t("已按接收端屏幕自动匹配", "Auto-matched to the receiver's display")
                             : lang.t("刷新率与下方「刷新率 / 帧率」一致", "Refresh rate matches “Refresh rate / FPS” below"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Toggle(lang.t("HiDPI 2× 渲染", "HiDPI 2× rendering"), isOn: $c.hidpi)
                            .disabled(c.running)
                            .onChange(of: c.hidpi) { _, on in if on { c.autoMatchOutToCanvas() } }
                        Text(c.hidpi
                             ? lang.t("逻辑工作区 \(c.hidpiLogicalLabel) · 按 \(c.canvasRes.label) 像素 2× 渲染，文字与图标更锐利",
                                      "Logical workspace \(c.hidpiLogicalLabel) · rendered at 2× of \(c.canvasRes.label) pixels for sharper text and icons")
                             : lang.t("将物理像素按 2× 渲染（逻辑分辨率减半），例如 2880×1800 → 1440×900，接近 Mac 视网膜屏观感",
                                      "Render physical pixels at 2× (halving the logical resolution), e.g. 2880×1800 → 1440×900 for a Retina-like look"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 20)
                    }
                } else {
                    HStack(alignment: .center, spacing: 10) {
                        rowLabel(lang.t("推送已有显示器", "Existing display"))
                        Picker("", selection: $c.displayIdx) {
                            ForEach(c.displays.indices, id: \.self) { i in
                                Text(c.displays[i].label).tag(i)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 300)
                        .disabled(c.running)
                        Button(lang.t("刷新列表", "Refresh List")) { c.refreshDisplays() }
                            .controlSize(.small)
                            .disabled(c.running)
                        Spacer(minLength: 0)
                    }
                    Text(lang.t("不创建虚拟屏，直接把所选屏幕投到 Windows；此模式不转发键鼠，也不会改动 Mac 的显示器布局。",
                                "Cast an existing display to Windows without creating a virtual screen. Input forwarding is disabled and the Mac display layout is left untouched."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider().overlay(Color.primary.opacity(0.06))

                VStack(alignment: .leading, spacing: 3) {
                    Toggle(lang.t("HDR10 投屏（HEVC Main10 · 10-bit BT.2020/PQ）", "HDR10 casting (HEVC Main10 · 10-bit BT.2020/PQ)"), isOn: $c.hdr)
                        .disabled(c.running || !SenderController.hdrCapable)
                    Text(SenderController.hdrCapable
                         ? lang.t("提升亮部与高饱和色彩的动态范围；接收端也需开启 HDR 才能按 HDR 上屏，否则自动色调映射为 SDR。关闭时使用 SDR H.264（兼容性最好）。",
                                  "Expands dynamic range for highlights and saturated colors. The receiver must also enable HDR to present it natively; otherwise it is tone-mapped to SDR. When off, SDR H.264 is used for best compatibility.")
                         : lang.t("当前设备不支持 HDR10 采集（需 Apple Silicon 与 macOS 15 及以上），将保持 SDR H.264。",
                                  "This Mac does not support HDR10 capture (requires Apple Silicon and macOS 15 or later); SDR H.264 will be used."))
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
                sectionHeader(icon: "slider.horizontal.3",
                              title: lang.t("推流参数", "Streaming"),
                              subtitle: lang.t("分辨率、帧率与码率", "Resolution, frame rate and bitrate"))

                VStack(alignment: .leading, spacing: 3) {
                    Toggle(lang.t("按接收端屏幕自动适配", "Auto-match the receiver's display"), isOn: $c.autoAdapt)
                        .disabled(c.running)
                        .onChange(of: c.autoAdapt) { _, on in if on { c.reapplyAutoAdapt() } }
                    Text(lang.t("根据接收端屏幕自动选择画布、推流分辨率、帧率与码率",
                                "Automatically choose canvas, stream resolution, frame rate and bitrate from the receiver's screen"))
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
                        Text(lang.language == .en ? c.autoAdaptSummaryEN : c.autoAdaptSummary)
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
                        rowLabel(lang.t("推流分辨率", "Stream resolution"))
                        if c.autoAdapt {
                            Text(c.outRes.label)
                                .font(.system(size: 13, weight: .medium))
                                .monospacedDigit()
                            Text(lang.t("按接收端屏幕 \(c.pairedDeviceOnline?.screenLabel ?? "已配对设备") 自动匹配",
                                        "Auto-matched to receiver \(c.pairedDeviceOnline?.screenLabel ?? "paired device")"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("", selection: $c.outIdx) {
                                ForEach(0..<SenderController.outPresets.count, id: \.self) { i in
                                    Text(SenderController.outPresets[i].label + (i == 2 ? lang.t("（16:10 · 推荐 · 2K 屏 1:1）", " (16:10 · Recommended · 1:1 for 2K)") : "")).tag(i)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 280)
                            .disabled(c.running)
                            if c.hidpi && c.canvasRes.w > 2560 && c.outRes.w <= 2560 {
                                Text(lang.t("采集端自动等比缩到 \(c.outRes.label) 编码（帧率不降，逻辑 \(c.hidpiLogicalLabel) 不变）",
                                            "Capture scales proportionally to \(c.outRes.label) for encoding (frame rate unchanged, logical \(c.hidpiLogicalLabel) stays the same)"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            } else if c.hidpi && c.outRes.w != c.canvasRes.w {
                                Text(lang.t("HiDPI：建议选 \(c.canvasRes.label)（与虚拟屏 1:1 最清晰）",
                                            "HiDPI: \(c.canvasRes.label) is recommended (1:1 with the virtual display for maximum sharpness)"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.orange)
                            } else {
                                Text(lang.t("Windows 端会全屏放大显示", "Windows will scale it up to fill the display"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                } else {
                    HStack(alignment: .center, spacing: 10) {
                        rowLabel(lang.t("推流分辨率", "Stream resolution"))
                        Text(c.autoResLabel)
                            .font(.system(size: 13, weight: .medium))
                            .monospacedDigit()
                        Text(lang.t("按所选屏幕宽高比自动计算（宽 1920）", "Calculated from the selected display's aspect ratio (width 1920)"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                }

                HStack(alignment: .center, spacing: 10) {
                    rowLabel(lang.t("刷新率 / 帧率", "Refresh / FPS"))
                    Picker("", selection: $c.fpsIdx) {
                        ForEach(0..<SenderController.fpsPresets.count, id: \.self) { i in
                            Text("\(SenderController.fpsPresets[i]) Hz").tag(i)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .disabled(c.running || c.autoAdapt)
                    Text(c.useVirtual
                         ? lang.t("虚拟屏刷新率、采集与编码帧率保持一致", "Virtual display refresh, capture and encoding FPS stay in sync")
                         : lang.t("采集与编码帧率", "Capture and encoding frame rate"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }

                HStack(alignment: .center, spacing: 10) {
                    rowLabel(lang.t("码率", "Bitrate"))
                    Slider(value: $c.bitrate, in: 10...100, step: 5)
                        .frame(width: 240)
                        .disabled(c.running || c.autoAdapt)
                    Text("\(Int(c.bitrate)) Mbps")
                        .font(.system(size: 13, weight: .medium))
                        .monospacedDigit()
                        .frame(width: 82, alignment: .leading)
                    if c.useVirtual && c.outRes.w >= 2560 {
                        Text(lang.t("2560×1600@120 建议 60 Mbps 以上", "60 Mbps or higher is recommended for 2560×1600@120"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                Divider().overlay(Color.primary.opacity(0.06))

                VStack(alignment: .leading, spacing: 3) {
                    Toggle(lang.t("转发键鼠到 Windows 本机", "Forward keyboard & mouse to Windows"), isOn: $c.forwardInput)
                        .disabled(c.running || !c.useVirtual)
                    Text(lang.t("默认关闭：鼠标与键盘直接操作虚拟屏内容。仅当想用 Mac 键鼠控制 Windows 本机、且接收端不全屏遮挡时再开启。",
                                "Off by default: mouse and keyboard operate inside the virtual display. Enable only when you want to control the Windows desktop with the Mac's input and the receiver is not covering it in full screen."))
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
                sectionHeader(icon: "arrow.left.arrow.right",
                              title: lang.t("接收 Windows 画面", "Receive from Windows"),
                              subtitle: lang.t("三步开始接收", "Three steps to start receiving"))

                VStack(alignment: .leading, spacing: 10) {
                    stepRow("1", lang.t("点上方「启动接收」：Mac 在后台等待，不会抢占桌面或创建虚拟屏",
                                        "Click “Start Receiving” above: the Mac waits in the background without taking over the desktop or creating a virtual display"))
                    stepRow("2", lang.t("在 Windows 打开 DuoCast，顶部切到「投屏到 Mac」→ 选择这台 Mac → 点「开始投屏」",
                                        "On Windows, open DuoCast, switch to “Cast to Mac” → choose this Mac → click “Start Casting”"))
                    stepRow("3", lang.t("Mac 自动弹出窗口显示 Windows 画面（默认窗口化，可拖动缩放；控制台可切到「全屏」）；按 Esc 退出接收",
                                        "A window opens automatically on the Mac with the Windows screen (windowed by default, draggable and resizable; switch to Full Screen in the console). Press Esc to exit."))
                }

                Divider().overlay(Color.primary.opacity(0.06))

                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 1)
                    Text(lang.t("本机 · \(SelfIdentity.hostName) · \(SelfIdentity.model) · \(SelfIdentity.networkSummary()) · ID \(SelfIdentity.deviceId)",
                                "This Mac · \(SelfIdentity.hostName) · \(SelfIdentity.model) · \(SelfIdentity.networkSummary()) · ID \(SelfIdentity.deviceId)"))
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
                    sectionHeader(icon: "terminal",
                                  title: lang.t("运行日志", "Runtime Log"),
                                  subtitle: lang.t("保留最近 300 行 · 可选中复制", "Last 300 lines · selectable"))
                    Spacer()
                    Button(lang.t("清空", "Clear")) {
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
                                Text(lang.t("运行后这里会显示实时日志", "Live logs will appear here after starting"))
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

    private var footerBar: some View {
        GitHubFooterView()
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - In-app updates

enum UpdatePhase: Equatable {
    case idle
    case checking
    case upToDate(version: String)
    case available(version: String, downloadURL: URL, releaseURL: URL, size: Int64)
    case downloading(version: String, progress: Double)
    case extracting(version: String)
    case installing(version: String)
    case manualInstall(version: String, path: String)
    case failed(String)
}

/// 检查 GitHub Releases 最新版本，下载 macOS 更新包并借助一个脱离进程的小脚本完成替换和重启。
final class UpdateManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = UpdateManager()

    @Published var phase: UpdatePhase = .idle

    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var stagingDir: URL?
    private var zipURL: URL?
    private var pendingVersion = ""
    private var downloadCompleted = false
    private let workQueue = DispatchQueue(label: "com.duocast.update", qos: .userInitiated)

    var currentVersion: String {
        if let override = ProcessInfo.processInfo.environment["DUOCAST_VERSION_OVERRIDE"], !override.isEmpty { return override }
        return Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? duocastVersion
    }

    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .extracting, .installing: return true
        default: return false
        }
    }

    private static func versionParts(_ raw: String) -> [Int] {
        let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        return cleaned.split(separator: ".").map { part in
            Int(String(part.prefix(while: { $0.isNumber }))) ?? 0
        }
    }

    private static func compare(_ a: [Int], _ b: [Int]) -> Int {
        let n = max(a.count, b.count)
        for i in 0..<n {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y ? 1 : -1 }
        }
        return 0
    }

    private func localizedError(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet:
                return L("网络不可用，请检查连接后重试", "No internet connection. Check your network and try again.")
            case NSURLErrorTimedOut:
                return L("连接超时，请稍后重试", "The request timed out. Please try again.")
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost:
                return L("无法连接更新服务器，请检查网络或代理", "Could not reach the update server. Check your network or proxy.")
            default:
                break
            }
        }
        return L("更新失败：", "Update failed: ") + ns.localizedDescription
    }

    private func fail(_ message: String) {
        DispatchQueue.main.async { self.phase = .failed(message) }
    }

    func check() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isBusy else { return }
            self.phase = .checking
            var request = URLRequest(url: duocastLatestReleaseAPI)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("DuoCast/\(self.currentVersion)", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 15
            URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
                guard let self = self else { return }
                if let error = error {
                    self.fail(self.localizedError(error))
                    return
                }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let data = data else {
                    self.fail(L("无法读取 GitHub 发布信息，请稍后重试", "Could not read GitHub release information. Please try again."))
                    return
                }
                do {
                    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let tag = obj["tag_name"] as? String,
                          let assets = obj["assets"] as? [[String: Any]] else {
                        self.fail(L("更新信息格式异常", "Unexpected release information format"))
                        return
                    }
                    let releaseURL = URL(string: (obj["html_url"] as? String) ?? "") ?? duocastRepoURL
                    let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                    let remote = Self.versionParts(version)
                    let local = Self.versionParts(self.currentVersion)
                    if Self.compare(remote, local) > 0 {
                        // v1.10.1 起 macOS 按芯片架构分别打包，更新时只选择与当前进程匹配的安装包；
                        // 旧版 Universal 包（文件名不含架构标记）继续作为兼容回退。
                        let macAssets = assets.filter { item in
                            let name = (item["name"] as? String ?? "").lowercased()
                            return name.contains("macos") && name.hasSuffix(".zip")
                        }
                        let chosen = macAssets.first { item in
                            let name = (item["name"] as? String ?? "").lowercased()
#if arch(arm64)
                            return name.contains("applesilicon") || name.contains("arm64")
#else
                            return name.contains("intel") || name.contains("x86_64") || name.contains("x64")
#endif
                        } ?? macAssets.first { item in
                            let name = (item["name"] as? String ?? "").lowercased()
                            return !name.contains("applesilicon") && !name.contains("intel") && !name.contains("arm64") && !name.contains("x86_64")
                        }
                        guard let asset = chosen,
                              let rawURL = asset["browser_download_url"] as? String,
                              let downloadURL = URL(string: rawURL) else {
                            self.fail(L("该版本没有适用于当前 Mac 芯片的 macOS 更新包", "This release has no macOS package for this Mac's chip"))
                            return
                        }
                        let size = Int64(asset["size"] as? Int ?? 0)
                        DispatchQueue.main.async {
                            self.phase = .available(version: version, downloadURL: downloadURL, releaseURL: releaseURL, size: size)
                        }
                    } else {
                        DispatchQueue.main.async { self.phase = .upToDate(version: self.currentVersion) }
                    }
                } catch {
                    self.fail(self.localizedError(error))
                }
            }.resume()
        }
    }

    func downloadAndInstall() {
        guard case let .available(version, url, _, _) = phase else { return }
        phase = .downloading(version: version, progress: 0)
        pendingVersion = version
        downloadCompleted = false

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DuoCastUpdate-\(UUID().uuidString)", isDirectory: true)
        do { try fm.createDirectory(at: tmp, withIntermediateDirectories: true) } catch {
            fail(localizedError(error)); return
        }
        stagingDir = tmp
        zipURL = tmp.appendingPathComponent("DuoCast-\(version)-macOS.zip")

        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        session = s
        var request = URLRequest(url: url)
        request.setValue("DuoCast/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let t = s.downloadTask(with: request)
        task = t
        t.resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let progress = totalBytesExpectedToWrite > 0 ? min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) : 0
        let v = pendingVersion
        DispatchQueue.main.async {
            if case .downloading = self.phase { self.phase = .downloading(version: v, progress: progress) }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let dst = zipURL else { return }
        do {
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: location, to: dst)
            downloadCompleted = true
            let v = pendingVersion
            DispatchQueue.main.async { self.phase = .extracting(version: v) }
            workQueue.async { [weak self] in self?.extractAndInstall(zip: dst, version: v) }
        } catch {
            fail(localizedError(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error, !downloadCompleted {
            fail(localizedError(error))
        }
        session.finishTasksAndInvalidate()
        if self.session === session { self.session = nil }
    }

    private func extractAndInstall(zip: URL, version: String) {
        let fm = FileManager.default
        guard let staging = stagingDir else { return }
        let unpacked = staging.appendingPathComponent("unpacked", isDirectory: true)
        try? fm.removeItem(at: unpacked)
        do { try fm.createDirectory(at: unpacked, withIntermediateDirectories: true) } catch {
            fail(localizedError(error)); return
        }

        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, unpacked.path]
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = FileHandle.nullDevice
        do { try ditto.run(); ditto.waitUntilExit() } catch {
            fail(localizedError(error)); return
        }
        guard ditto.terminationStatus == 0 else {
            fail(L("解压更新包失败，请稍后重试", "Could not extract the update package. Please try again."))
            return
        }

        var foundApp: URL?
        if let enumerator = fm.enumerator(at: unpacked, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.pathExtension == "app" {
                foundApp = url
                break
            }
        }
        guard let newApp = foundApp else {
            fail(L("更新包内没有找到 DuoCast.app", "DuoCast.app was not found in the update package"))
            return
        }
        let expectedID = Bundle.main.bundleIdentifier ?? "com.duocast.control"
        guard let newBundle = Bundle(url: newApp), newBundle.bundleIdentifier == expectedID else {
            fail(L("更新包校验失败：应用标识不匹配", "Update verification failed: bundle identifier mismatch"))
            return
        }

        let env = ProcessInfo.processInfo.environment
        // 自动化测试入口：把新 App 安装到指定目录并停在那里，不重启当前实例。
        if let testDest = env["DUOCAST_UPDATE_DEST"], !testDest.isEmpty {
            let destURL = URL(fileURLWithPath: testDest)
            do {
                try? fm.removeItem(at: destURL)
                try fm.copyItem(at: newApp, to: destURL)
                try? fm.removeItem(at: staging)
                DispatchQueue.main.async { self.phase = .manualInstall(version: version, path: destURL.path) }
            } catch {
                fail(localizedError(error))
            }
            return
        }

        let currentBundle = Bundle.main.bundleURL
        let currentPath = currentBundle.path
        var destination: URL
        if currentBundle.pathExtension == "app",
           !currentPath.contains("/AppTranslocation/"),
           !currentPath.hasPrefix("/private/var/folders/"),
           fm.isWritableFile(atPath: currentBundle.deletingLastPathComponent().path) {
            destination = currentBundle
        } else {
            destination = URL(fileURLWithPath: "/Applications/DuoCast.app")
        }

        let destinationParent = destination.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: destinationParent.path) else {
            // 没有安装目录写权限时，把更新包放进「下载」并提示用户手动安装。
            let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? fm.homeDirectoryForCurrentUser
            let saved = downloads.appendingPathComponent("DuoCast-\(version)-macOS.zip")
            do {
                try? fm.removeItem(at: saved)
                try fm.copyItem(at: zip, to: saved)
                try? fm.removeItem(at: staging)
                DispatchQueue.main.async { self.phase = .manualInstall(version: version, path: saved.path) }
            } catch {
                fail(localizedError(error))
            }
            return
        }

        let helperURL = staging.appendingPathComponent("install-update.sh")
        let script = """
        #!/bin/sh
        OLD_PID="$1"
        DEST="$2"
        NEW_APP="$3"
        TMP_DIR="$4"
        i=0
        while kill -0 "$OLD_PID" 2>/dev/null && [ "$i" -lt 120 ]; do
          /bin/sleep 0.15
          i=$((i+1))
        done
        /bin/sleep 0.35
        BACKUP="${DEST}.duocast-old.$$"
        if [ -e "$DEST" ]; then /bin/mv "$DEST" "$BACKUP" 2>/dev/null || true; fi
        if /usr/bin/ditto "$NEW_APP" "$DEST"; then
          /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true
          /usr/bin/open "$DEST"
          /bin/rm -rf "$BACKUP" "$TMP_DIR"
        else
          /bin/rm -rf "$DEST"
          if [ -e "$BACKUP" ]; then
            /bin/mv "$BACKUP" "$DEST" 2>/dev/null || true
            /usr/bin/open "$DEST" 2>/dev/null || true
          fi
          /bin/rm -rf "$TMP_DIR"
        fi
        """
        do {
            try script.write(to: helperURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)
            DispatchQueue.main.async { self.phase = .installing(version: version) }
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = [helperURL.path, String(ProcessInfo.processInfo.processIdentifier),
                                destination.path, newApp.path, staging.path]
            helper.standardInput = FileHandle.nullDevice
            helper.standardOutput = FileHandle.nullDevice
            helper.standardError = FileHandle.nullDevice
            try helper.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { NSApp.terminate(nil) }
        } catch {
            fail(localizedError(error))
        }
    }
}

// MARK: - Settings UI

/// App 图标展示（自动读取当前 Bundle 的图标，与 Dock / 关于卡片保持同一套视觉）
struct BrandIcon: View {
    let size: CGFloat

    var body: some View {
        Group {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
            } else {
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .fill(LinearGradient(colors: [Color.accentColor, Color.accentColor.opacity(0.72)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(
                        Image(systemName: "display.2")
                            .font(.system(size: size * 0.45, weight: .semibold))
                            .foregroundStyle(.white)
                    )
            }
        }
        .frame(width: size, height: size)
        .shadow(color: Color.black.opacity(0.16), radius: 7, x: 0, y: 3)
    }
}

struct MotionButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.955
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1)
            .offset(y: configuration.isPressed ? 1 : 0)
            .brightness(configuration.isPressed ? -0.035 : 0)
            .animation(.spring(response: 0.26, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

struct SupportActionTile: View {
    let icon: String
    let title: String
    let subtitle: String
    let accent: Color
    let trailing: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(accent.opacity(hovering ? 0.25 : 0.16))
                        .frame(width: 40, height: 40)
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(accent)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(.primary)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                Text(trailing).font(.system(size: 12, weight: .bold)).foregroundStyle(accent.opacity(0.95))
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(LinearGradient(colors: [accent.opacity(hovering ? 0.16 : 0.085), Color.primary.opacity(0.025)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(accent.opacity(hovering ? 0.55 : 0.24), lineWidth: 1)
            )
            .shadow(color: accent.opacity(hovering ? 0.22 : 0.06), radius: hovering ? 12 : 6, x: 0, y: hovering ? 4 : 2)
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(MotionButtonStyle())
        .scaleEffect(hovering ? 1.012 : 1)
        .offset(y: hovering ? -1.5 : 0)
        .animation(.spring(response: 0.32, dampingFraction: 0.74), value: hovering)
        .onHover { hovering = $0 }
    }
}

struct TipHeartsBurst: View {
    let trigger: Int
    @State private var progress: CGFloat = 0

    var body: some View {
        let fade = max(0, sin(Double(progress) * Double.pi))
        ZStack {
            ForEach(0..<6, id: \.self) { i in
                let x = CGFloat((i % 3) - 1) * 24 + CGFloat(i - 2) * 5
                Image(systemName: i % 2 == 0 ? "heart.fill" : "sparkle")
                    .font(.system(size: i % 2 == 0 ? 12 : 9, weight: .semibold))
                    .foregroundStyle((i % 2 == 0 ? Color.green : Color.mint).opacity(fade * 0.9))
                    .offset(x: x * progress, y: -14 - 58 * progress - CGFloat(i % 3) * 7)
                    .scaleEffect(0.45 + 0.75 * progress)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: trigger) { _, _ in
            progress = 0
            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.95)) { progress = 1 }
            }
        }
    }
}

struct GitHubFooterView: View {
    @StateObject private var lang = LanguageStore.shared

    private var markImage: NSImage {
        let img = NSImage(named: "github_mark") ?? NSImage()
        img.isTemplate = true
        return img
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider().overlay(Color.primary.opacity(0.06))
            HStack(spacing: 7) {
                Text(lang.t("DuoCast 免费开源", "DuoCast is free & open source"))
                    .foregroundStyle(.secondary)
                Text("·").foregroundStyle(.tertiary)
                Button {
                    NSWorkspace.shared.open(duocastRepoURL)
                } label: {
                    HStack(spacing: 4) {
                        Image(nsImage: markImage)
                            .renderingMode(.template)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 12, height: 12)
                        Text(lang.t("在 GitHub 点 Star", "Star on GitHub"))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .contentShape(Rectangle())
                }
                .buttonStyle(MotionButtonStyle(pressedScale: 0.94))
                .help(lang.t("在浏览器中打开 GitHub 仓库：","Open the GitHub repository in your browser: ") + duocastRepoURL.absoluteString)
                Text("·").foregroundStyle(.tertiary)
                Button {
                    NSWorkspace.shared.open(duocastRepoURL)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "heart")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(lang.t("支持开发", "Support development"))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .contentShape(Rectangle())
                }
                .buttonStyle(MotionButtonStyle(pressedScale: 0.94))
                .help(lang.t("在 GitHub 上 Star 或关注 DuoCast", "Star or follow DuoCast on GitHub"))
            }
            .font(.system(size: 11.5, weight: .medium))
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(0.018))
        }
    }
}

struct SettingsView: View {
    @StateObject private var lang = LanguageStore.shared
    @StateObject private var updater = UpdateManager.shared
    let onClose: () -> Void

    @State private var showDonation = false
    @State private var tipPulse = 0
    @Namespace private var langNamespace

    var body: some View {
        VStack(spacing: 0) {
            settingsHeader
            Divider().overlay(Color.primary.opacity(0.06))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    languageCard
                    updateCard
                    supportCard
                    aboutCard
                }
                .padding(.horizontal, 24)
                .padding(.top, 16)
                .padding(.bottom, 24)
                .frame(maxWidth: 780)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.visible)
            GitHubFooterView()
        }
        .onAppear {
            if case .idle = updater.phase { updater.check() }
        }
    }

    // MARK: Header

    private var settingsHeader: some View {
        HStack(spacing: 12) {
            Button(action: onClose) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .bold))
                    Text(lang.t("返回", "Back")).font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(Color.primary.opacity(0.86))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.09), lineWidth: 1))
            }
            .buttonStyle(MotionButtonStyle())
            .help(lang.t("返回控制台（⌘[）", "Back to console"))

            BrandIcon(size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(lang.t("设置", "Settings")).font(.system(size: 23, weight: .bold))
                    Text("v\(duocastVersion)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                Text(lang.t("界面语言、软件更新与支持作者", "Language, updates and supporting the project"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
        .padding(.bottom, 14)
        .frame(maxWidth: 780)
        .frame(maxWidth: .infinity)
    }

    // MARK: Shared styling

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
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
                        LinearGradient(colors: [Color.primary.opacity(0.11), Color.primary.opacity(0.045)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 1
                    )
            )
    }

    private func sectionHeader(icon: String, title: String, subtitle: String) -> some View {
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
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func secondaryLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 11.5, weight: .semibold))
            Text(title).font(.system(size: 12.5, weight: .semibold))
        }
        .foregroundStyle(Color.primary.opacity(0.88))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
    }

    private func primaryLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 11.5, weight: .semibold))
            Text(title).font(.system(size: 12.5, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 15)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LinearGradient(colors: [Color.accentColor, Color.accentColor.opacity(0.74)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        )
        .shadow(color: Color.accentColor.opacity(0.28), radius: 8, x: 0, y: 3)
    }

    // MARK: Language

    private var languageCard: some View {
        card {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(icon: "globe",
                              title: lang.t("界面语言", "Language"),
                              subtitle: lang.t("即时切换整个控制台的中文 / English", "Switch the whole console between 中文 and English instantly"))
                HStack(spacing: 4) {
                    ForEach(AppLanguage.allCases, id: \.self) { item in
                        let selected = lang.language == item
                        Button {
                            guard lang.language != item else { return }
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.76)) {
                                lang.language = item
                            }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: item == .zh ? "character.bubble.fill" : "character.bubble")
                                    .font(.system(size: 12, weight: .semibold))
                                Text(item.nativeName)
                                    .font(.system(size: 12.5, weight: .semibold))
                                if selected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 11, weight: .semibold))
                                        .transition(.scale.combined(with: .opacity))
                                }
                            }
                            .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.82))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .frame(minWidth: 132)
                            .background(
                                ZStack {
                                    if selected {
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(LinearGradient(colors: [Color.accentColor, Color.accentColor.opacity(0.74)],
                                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                                            .matchedGeometryEffect(id: "languagePill", in: langNamespace)
                                    }
                                }
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(MotionButtonStyle())
                        .accessibilityLabel(item.nativeName)
                        .accessibilityValue(selected ? lang.t("已选择", "Selected") : lang.t("未选择", "Not selected"))
                    }
                }
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.045)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))

                Text(lang.t("切换后立即生效，并会记住你的选择。", "Takes effect immediately and is remembered on this Mac."))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Updates

    private struct StatusInfo {
        let text: String
        let icon: String
        let color: Color
        let progress: Double?
        let releaseURL: URL?
    }

    private var updateInfo: StatusInfo {
        switch updater.phase {
        case .idle:
            return StatusInfo(text: lang.t("点击「检查更新」，从 GitHub Releases 获取最新版本。", "Click “Check for Updates” to query the latest GitHub release."),
                              icon: "arrow.triangle.2.circlepath", color: .secondary, progress: nil, releaseURL: nil)
        case .checking:
            return StatusInfo(text: lang.t("正在连接 GitHub 检查新版本…", "Checking GitHub for a newer release…"),
                              icon: "arrow.triangle.2.circlepath", color: Color.accentColor, progress: nil, releaseURL: nil)
        case .upToDate(let version):
            return StatusInfo(text: lang.t("已是最新版本（v\(version)）", "You're up to date (v\(version))"),
                              icon: "checkmark.seal.fill", color: .green, progress: nil, releaseURL: nil)
        case .available(let version, _, let releaseURL, _):
            return StatusInfo(text: lang.t("发现新版本 v\(version)，可直接下载并安装。", "New version v\(version) is available — download and install directly."),
                              icon: "sparkles", color: Color.accentColor, progress: nil, releaseURL: releaseURL)
        case .downloading(let version, let progress):
            return StatusInfo(text: lang.t("正在下载 v\(version) · \(Int(progress * 100))%", "Downloading v\(version) · \(Int(progress * 100))%"),
                              icon: "arrow.down.circle.fill", color: Color.accentColor, progress: progress, releaseURL: nil)
        case .extracting:
            return StatusInfo(text: lang.t("下载完成，正在解压更新包…", "Download complete — extracting the update…"),
                              icon: "shippingbox.fill", color: Color.accentColor, progress: nil, releaseURL: nil)
        case .installing(let version):
            return StatusInfo(text: lang.t("正在安装 v\(version)，DuoCast 即将重新启动…", "Installing v\(version) — DuoCast will relaunch shortly…"),
                              icon: "checkmark.circle.fill", color: .green, progress: nil, releaseURL: nil)
        case .manualInstall(let version, let path):
            return StatusInfo(text: lang.t("v\(version) 更新包已保存：\(URL(fileURLWithPath: path).lastPathComponent)", "v\(version) package saved: \(URL(fileURLWithPath: path).lastPathComponent)"),
                              icon: "checkmark.circle.fill", color: .green, progress: nil, releaseURL: nil)
        case .failed(let message):
            return StatusInfo(text: message, icon: "exclamationmark.triangle.fill", color: .orange, progress: nil, releaseURL: nil)
        }
    }

    private var updateCard: some View {
        let info = updateInfo
        return card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    sectionHeader(icon: "arrow.triangle.2.circlepath.circle.fill",
                                  title: lang.t("软件更新", "Software Update"),
                                  subtitle: lang.t("通过 GitHub Releases 检查并直接下载安装更新", "Check GitHub Releases and install updates directly in the app"))
                    Spacer(minLength: 8)
                    Text("v\(updater.currentVersion)")
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 1))
                }

                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: info.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(info.color)
                        .frame(width: 20, height: 20)
                        .id(info.icon + info.text)
                        .transition(.scale(scale: 0.5).combined(with: .opacity))
                    VStack(alignment: .leading, spacing: 7) {
                        Text(info.text)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(info.color == .secondary ? Color.secondary : info.color)
                            .fixedSize(horizontal: false, vertical: true)
                        if let progress = info.progress {
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                                .tint(Color.accentColor)
                                .animation(.easeOut(duration: 0.2), value: progress)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(11)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(info.color.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(info.color.opacity(0.16), lineWidth: 1))
                .animation(.spring(response: 0.38, dampingFraction: 0.78), value: updater.phase)

                HStack(spacing: 9) {
                    if case .checking = updater.phase {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(lang.t("正在检查…", "Checking…")).font(.system(size: 12.5, weight: .semibold))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
                    } else {
                        Button {
                            updater.check()
                        } label: {
                            secondaryLabel(lang.t("检查更新", "Check for Updates"), icon: "arrow.clockwise")
                        }
                        .buttonStyle(MotionButtonStyle())
                        .disabled(updater.isBusy)
                    }

                    switch updater.phase {
                    case .available(let version, _, _, _):
                        Button {
                            updater.downloadAndInstall()
                        } label: {
                            primaryLabel(lang.t("下载并安装 v\(version)", "Download & Install v\(version)"), icon: "arrow.down.circle.fill")
                        }
                        .buttonStyle(MotionButtonStyle())
                    case .downloading, .extracting:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(lang.t("处理中…", "Working…")).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                    case .installing:
                        Text(lang.t("即将重启", "Relaunching"))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 12)
                    case .manualInstall(_, let path):
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                        } label: {
                            primaryLabel(lang.t("在访达中显示", "Show in Finder"), icon: "folder")
                        }
                        .buttonStyle(MotionButtonStyle())
                    default:
                        EmptyView()
                    }

                    if let releaseURL = info.releaseURL {
                        Button {
                            NSWorkspace.shared.open(releaseURL)
                        } label: {
                            secondaryLabel(lang.t("发布说明", "Release Notes"), icon: "doc.text")
                        }
                        .buttonStyle(MotionButtonStyle())
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: Support & donation

    private var supportCard: some View {
        card {
            VStack(alignment: .leading, spacing: 14) {
                sectionHeader(icon: "heart.text.square.fill",
                              title: lang.t("联系与支持", "Contact & Support"),
                              subtitle: lang.t("遇到问题或想支持作者？都可以从这里开始", "Found a bug or want to support the author? Start here"))

                HStack(spacing: 12) {
                    SupportActionTile(icon: "exclamationmark.bubble.fill",
                                      title: lang.t("在 GitHub 提 Issue", "Open a GitHub Issue"),
                                      subtitle: lang.t("报告 Bug 或提出功能建议", "Report a bug or suggest a feature"),
                                      accent: Color.accentColor,
                                      trailing: "↗") {
                        NSWorkspace.shared.open(duocastIssuesURL)
                    }
                    .help(lang.t("在浏览器中打开 DuoCast 的 GitHub Issue 页面", "Open DuoCast's GitHub issue page in your browser"))

                    ZStack {
                        SupportActionTile(icon: "heart.fill",
                                          title: lang.t("微信打赏", "WeChat Tip"),
                                          subtitle: lang.t("请作者喝杯咖啡", "Buy the author a coffee"),
                                          accent: Color(red: 0.18, green: 0.74, blue: 0.38),
                                          trailing: showDonation ? "−" : "＋") {
                            tipPulse += 1
                            withAnimation(.spring(response: 0.46, dampingFraction: 0.78)) {
                                showDonation.toggle()
                            }
                        }
                        .help(lang.t("展开或收起微信打赏二维码", "Show or hide the WeChat QR code"))
                        TipHeartsBurst(trigger: tipPulse)
                    }
                }

                if showDonation {
                    donationPanel
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.94, anchor: .top).combined(with: .opacity).combined(with: .move(edge: .top)),
                            removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .top))
                        ))
                }
            }
        }
    }

    private var qrImageView: some View {
        Group {
            if let url = Bundle.main.url(forResource: "wechat_qr", withExtension: "jpg"),
               let image = NSImage(contentsOf: url) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "qrcode").font(.system(size: 42, weight: .medium))
                    Text("wechat_qr.jpg").font(.system(size: 10))
                }
                .foregroundStyle(.secondary)
            }
        }
        .frame(width: 164, height: 172)
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.green.opacity(0.30), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.20), radius: 10, x: 0, y: 4)
    }

    private var donationPanel: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(red: 0.18, green: 0.74, blue: 0.38))
                    Text(lang.t("微信扫码支持作者", "Scan with WeChat to support"))
                        .font(.system(size: 13, weight: .semibold))
                }
                Text(lang.t("如果这个软件能帮助到你，可以考虑给作者一些支持，感激不尽",
                            "If DuoCast has been helpful, consider supporting the author — it truly means a lot."))
                    .font(.system(size: 12.5, weight: .medium))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                Text(lang.t("打开微信 → 扫一扫 → 输入任意金额", "Open WeChat → Scan → enter any amount you like"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            qrImageView
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(LinearGradient(colors: [Color.green.opacity(0.10), Color.primary.opacity(0.03)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.green.opacity(0.24), lineWidth: 1)
        )
        .shadow(color: Color.green.opacity(0.12), radius: 18, x: 0, y: 6)
    }

    // MARK: About

    private var aboutCard: some View {
        card {
            HStack(spacing: 14) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 44, height: 44)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("DuoCast v\(duocastVersion)")
                        .font(.system(size: 14, weight: .semibold))
                    Text(lang.t("把闲置笔记本变成真正的副屏 · Apache-2.0 开源",
                                "Turn an idle laptop into a real wireless second screen · Apache-2.0"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text(lang.t("© 2026 mixsad · SwiftUI / WPF / C++ · Apple Silicon + Intel 通用 · Wi-Fi / 有线自动发现 · HDR10",
                                "© 2026 mixsad · SwiftUI / WPF / C++ · Universal · Wi-Fi / Wired auto-discovery · HDR10"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 8)
                Button {
                    NSWorkspace.shared.open(duocastRepoURL)
                } label: {
                    secondaryLabel(lang.t("GitHub 仓库", "GitHub Repo"), icon: "link")
                }
                .buttonStyle(MotionButtonStyle())
            }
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
    @StateObject private var lang = LanguageStore.shared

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
                        if device.linkWired {
                            badge(lang.t("有线", "Wired"), color: .green)
                        } else {
                            badge("Wi-Fi", color: .secondary)
                        }
                        if device.hdr { badge("HDR10", color: .cyan) }
                        if !device.model.isEmpty && device.model != device.name {
                            badge(device.model, color: .secondary)
                        }
                        if device.busy { badge(lang.t("使用中", "In use"), color: .orange) }
                        if !device.hwDec { badge(lang.t("软解回退", "SW decode"), color: .secondary) }
                    }
                    Text(device.localizedDetailLine(lang.language))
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
                        Text(lang.t("已配对", "Paired"))
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.accentColor)
                } else if hovering && !disabled {
                    HStack(spacing: 3) {
                        Text(lang.t("配对", "Pair"))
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
        .accessibilityLabel("\(device.name), \(device.model), \(device.hdr ? lang.t("支持 HDR10，", "HDR10, ") : "")\(device.localizedDetailLine(lang.language))")
        .accessibilityValue(selected ? lang.t("已配对", "Paired") : lang.t("未配对", "Not paired"))
        .help(lang.t("点击选择并自动配对这台 Windows 电脑：记住设备并自动更新 IP / 端口；发送模式下还会按它的屏幕自动适配画布、分辨率、帧率和码率",
                     "Click to select and auto-pair this Windows computer: remembers the device and updates IP / port automatically; in send mode it also matches canvas, resolution, frame rate and bitrate to its display"))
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
        WindowGroup("DuoCast") {
            ContentView()
                .environmentObject(controller)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 760, height: 780)
    }
}