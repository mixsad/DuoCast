// duocast-receiver.mm — DuoCast macOS 接收端（Windows → Mac 投屏）
// 监听 TCP 47777（DCC1 配置 + DCF1 帧）+ UDP 47777（DCV1 分片视频 / NACK / 关键帧请求）
// UDP 47779 自动发现应答（DCDQ1 -> DCDR1+JSON）
// VideoToolbox 低延迟硬件解码 + AVSampleBufferDisplayLayer 全屏显示

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <sys/sysctl.h>
#include <poll.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <time.h>
#include <errno.h>
#include <math.h>
#include <atomic>
#include <vector>
#include <string>
#include <mutex>
#include <thread>
#include <algorithm>
#include <cstdio>
#include <cstdint>
#include <cstring>

static std::atomic<int> gQuit{0};
static int gPort = 47777;
static int gDiscoverPort = 47779;
static std::string gFriendlyName;
static bool gDiscoveryDisabled = false;
// 默认窗口化显示：连接后以普通可缩放窗口出现，不再一上来就全屏盖住其他应用；--fullscreen 恢复全屏
static bool gWindowed = true;
// --hdr：允许 EDR 上屏（默认关：HDR 流会交给 CoreAnimation 色调映射为 SDR 显示；不支持时自动回退 SDR）
static bool gHdrEnabled = false;
static bool gHdrScreenAvailable = false;
static double gHdrPeakNits = 100.0;

// ---------------------------------------------------------------- display (main thread)
__strong NSWindow* gWindow = nil;
__strong AVSampleBufferDisplayLayer* gLayer = nil;
__strong NSTextField* gStatusLabel = nil;
static std::atomic<int> gUiFirstFrame{0};

@interface DuoCastWindow : NSWindow <NSWindowDelegate>
@end
@implementation DuoCastWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (void)windowWillClose:(NSNotification*)note {
    gQuit.store(1);
    dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
}
@end

@interface ReceiverView : NSView
@property (nonatomic, strong) AVSampleBufferDisplayLayer* displayLayer;
@property (nonatomic, strong) NSTextField* statusLabel;
@end

@implementation ReceiverView
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (void)layout {
    [super layout];
    self.displayLayer.frame = self.bounds;
    NSRect b = self.bounds;
    self.statusLabel.frame = NSMakeRect((b.size.width - 520) * 0.5, (b.size.height - 30) * 0.5, 520, 30);
}
- (void)keyDown:(NSEvent*)event {
    if (event.keyCode == 53) {      // Esc 退出接收
        gQuit.store(1);
        dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
    } else {
        [super keyDown:event];
    }
}
@end

static void SetupUI() {
    NSApplication* app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSScreen* screen = [NSScreen screens].firstObject ?: [NSScreen mainScreen];   // 固定用主屏，避免终端启动时 mainScreen 落到副屏
    NSRect screenFrame = screen ? screen.frame : NSMakeRect(0, 0, 1280, 800);
    if (screen) {
        gHdrScreenAvailable = screen.maximumExtendedDynamicRangeColorComponentValue > 1.05 ||
                              screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.05;
        gHdrPeakNits = 100.0 * MAX(1.0, (double)screen.maximumPotentialExtendedDynamicRangeColorComponentValue);
    }

    NSRect winRect = screenFrame;
    NSUInteger style = NSWindowStyleMaskBorderless;
    if (gWindowed) {
        // 普通可缩放窗口：约 1280×800（16:10），不超过主屏 86%，居中
        CGFloat w = MIN(1280.0, screenFrame.size.width * 0.86);
        CGFloat h = w * 10.0 / 16.0;
        if (h > screenFrame.size.height * 0.86) {
            h = screenFrame.size.height * 0.86;
            w = h * 16.0 / 10.0;
        }
        winRect = NSMakeRect(screenFrame.origin.x + (screenFrame.size.width - w) * 0.5,
                             screenFrame.origin.y + (screenFrame.size.height - h) * 0.5, w, h);
        style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
    }

    ReceiverView* view = [[ReceiverView alloc] initWithFrame:NSMakeRect(0, 0, winRect.size.width, winRect.size.height)];
    [view setWantsLayer:YES];
    view.layer.backgroundColor = CGColorCreateGenericRGB(0, 0, 0, 1);

    AVSampleBufferDisplayLayer* layer = [[AVSampleBufferDisplayLayer alloc] init];
    layer.frame = view.bounds;
    layer.videoGravity = AVLayerVideoGravityResizeAspect;
    layer.backgroundColor = CGColorCreateGenericRGB(0, 0, 0, 1);
    layer.opaque = YES;
    [view.layer addSublayer:layer];
    view.displayLayer = layer;

    NSString* hint = gWindowed ? @"等待 Windows 投屏…（Esc 退出 · 可拖动窗口边角缩放）" : @"等待 Windows 投屏…（Esc 退出）";
    NSTextField* label = [NSTextField labelWithString:hint];
    label.font = [NSFont systemFontOfSize:22 weight:NSFontWeightMedium];
    label.textColor = [NSColor colorWithWhite:0.9 alpha:1.0];
    label.alignment = NSTextAlignmentCenter;
    label.frame = NSMakeRect((winRect.size.width - 520) * 0.5, (winRect.size.height - 30) * 0.5, 520, 30);
    [view addSubview:label];
    view.statusLabel = label;

    DuoCastWindow* win = [[DuoCastWindow alloc] initWithContentRect:winRect
                                                          styleMask:style
                                                            backing:NSBackingStoreBuffered
                                                              defer:NO
                                                             screen:screen];
    win.releasedWhenClosed = NO;
    win.delegate = win;
    win.contentView = view;
    win.backgroundColor = [NSColor blackColor];
    win.opaque = YES;
    [win setTitle:@"DuoCast — Windows 画面"];
    if (gWindowed) {
        win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        win.level = NSNormalWindowLevel;
        win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;   // 绿色按钮可进入系统全屏
        win.hasShadow = YES;
        [win setContentMinSize:NSMakeSize(640, 400)];
    } else {
        win.level = CGShieldingWindowLevel();
        win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorFullScreenAuxiliary;
        win.hasShadow = NO;
    }
    [win orderOut:nil];

    gWindow = win;
    gLayer = layer;
    gStatusLabel = label;
}

// 只在真正有 Windows 发送端连上来时才全屏出现，平时在后台等待不打扰桌面
static void ShowReceiverWindow() {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gWindow) return;
        if (!gWindowed) {
            [NSApp setPresentationOptions:(NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar)];
        }
        [NSApp activateIgnoringOtherApps:YES];
        [gWindow makeKeyAndOrderFront:nil];
        [gWindow orderFrontRegardless];   // 后台启动的进程也能把窗口提到最前（不会盖满全屏）
        [gWindow makeFirstResponder:gWindow.contentView];
    });
}
static void HideReceiverWindow() {
    dispatch_async(dispatch_get_main_queue(), ^{
        [gWindow orderOut:nil];
        if (!gWindowed) {
            [NSApp setPresentationOptions:NSApplicationPresentationDefault];
        }
    });
}

static void SetStatus(NSString* text, BOOL show) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gStatusLabel) {
            gStatusLabel.stringValue = text ?: @"";
            gStatusLabel.hidden = !show;
        }
    });
}

// ---------------------------------------------------------------- logging
static void Log(const char* fmt, ...) {
    char buf[1024];
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tmv; localtime_r(&ts.tv_sec, &tmv);
    int n = snprintf(buf, sizeof(buf), "[%02d:%02d:%02d.%03ld] ", tmv.tm_hour, tmv.tm_min, tmv.tm_sec, ts.tv_nsec / 1000000);
    va_list ap; va_start(ap, fmt);
    vsnprintf(buf + n, sizeof(buf) - n, fmt, ap);
    va_end(ap);
    size_t l = strlen(buf);
    if (l == 0 || buf[l - 1] != '\n') { buf[l++] = '\n'; buf[l] = 0; }
    fputs(buf, stdout); fflush(stdout);
}

static inline uint16_t rd16(const uint8_t* p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static inline uint32_t rd32(const uint8_t* p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static inline uint64_t rd64(const uint8_t* p) { uint64_t v = 0; for (int i = 7; i >= 0; i--) v = (v << 8) | p[i]; return v; }
static uint64_t NowMs() {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

// ---------------------------------------------------------------- device info
static std::string JsonEsc(const std::string& s) {
    std::string o;
    for (unsigned char c : s) {
        if (c == '"' || c == '\\') { o += '\\'; o += (char)c; }
        else if (c == '\n') o += "\\n";
        else if (c >= 0x20) o += (char)c;
    }
    return o;
}
static std::string SysctlStr(const char* name) {
    char buf[256] = {}; size_t len = sizeof(buf) - 1;
    if (sysctlbyname(name, buf, &len, nullptr, 0) == 0) return std::string(buf);
    return std::string();
}
static std::string LocalIPv4() {
    struct ifaddrs* ifa = nullptr;
    if (getifaddrs(&ifa) != 0) return "127.0.0.1";
    std::string prefer, fallback;
    for (struct ifaddrs* p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        char ip[64] = {};
        inet_ntop(AF_INET, &((struct sockaddr_in*)p->ifa_addr)->sin_addr, ip, sizeof(ip));
        std::string s = ip;
        if (s.rfind("127.", 0) == 0) continue;
        if (p->ifa_name && !strcmp(p->ifa_name, "en0")) { prefer = s; break; }
        if (fallback.empty()) fallback = s;
    }
    freeifaddrs(ifa);
    return !prefer.empty() ? prefer : (!fallback.empty() ? fallback : "127.0.0.1");
}
// 按请求来源选路，返回本机面向该对端的 IPv4（多网卡时可能是 Thunderbolt Bridge / USB 网卡）
static std::string LocalIPv4ForPeer(const sockaddr_in& peer) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return LocalIPv4();
    sockaddr_in dst = peer;
    dst.sin_port = htons((uint16_t)gDiscoverPort);
    std::string ip = LocalIPv4();
    if (connect(fd, (const sockaddr*)&dst, sizeof(dst)) == 0) {
        sockaddr_in me = {}; socklen_t ml = sizeof(me);
        if (getsockname(fd, (sockaddr*)&me, &ml) == 0) {
            char b[64] = {}; inet_ntop(AF_INET, &me.sin_addr, b, sizeof(b));
            if (b[0] && strcmp(b, "0.0.0.0") != 0) ip = b;
        }
    }
    close(fd);
    return ip;
}
static std::string DeviceId() {
    std::string hw = SysctlStr("IOPlatformUUID");
    if (hw.empty()) hw = SysctlStr("kern.uuid");
    if (hw.empty()) hw = "mac";
    uint64_t h = 1469598103934665603ULL;
    for (unsigned char c : hw) { h ^= c; h *= 1099511628211ULL; }
    char b[40]; snprintf(b, sizeof(b), "mac-%016llx", (unsigned long long)h);
    return b;
}
static std::string HostName() {
    if (!gFriendlyName.empty()) return gFriendlyName;
    char hn[256] = {}; gethostname(hn, sizeof(hn) - 1);
    return hn[0] ? std::string(hn) : std::string("MacBook");
}
static std::string GpuName() {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (dev && dev.name) return std::string(dev.name.UTF8String);
    }
    return std::string("GPU");
}
static int MainDisplayRefresh() {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(CGMainDisplayID());
    int r = mode ? (int)llround(CGDisplayModeGetRefreshRate(mode)) : 60;
    if (mode) CFRelease(mode);
    return r > 0 ? r : 60;
}

// ---------------------------------------------------------------- network state
static int gListenFd = -1, gClientFd = -1, gUdpFd = -1, gDiscFd = -1;
static sockaddr_in gClientAddr = {};
static std::vector<uint8_t> gRx;
static size_t gRxOff = 0;
static bool gStreamConfigured = false;   // 已收到有效 DCC1（HEVC 时参数集可能尚未到达）
static bool gGotConfig = false;          // 解码器已就绪
static int gCfgW = 0, gCfgH = 0, gCfgFps = 60;
static int gCfgCodec = 0;                // 0=H.264 8-bit, 1=HEVC Main10
static bool gCfgHdr = false;             // 流为 HDR10/PQ

static const int kUdpChunk = 1180;
static const int kUdpSlots = 256;   // 发送端历史环 128 帧；接收槽位必须大于它，避免启动/卡顿后旧帧被新帧覆盖
static const uint32_t kUdpMaxFrame = 8u * 1024 * 1024;
struct UdpSlot {
    bool used = false, complete = false, key = false;
    uint32_t seq = 0, frameLen = 0;
    uint16_t fragCount = 0, got = 0;
    uint32_t nackSent = 0;
    uint8_t nackRounds = 0;
    uint64_t firstTick = 0, lastNackTick = 0;
    std::vector<uint8_t> data;
    std::vector<uint8_t> bmp;
    inline bool bit(int i) const { return (bmp[i >> 3] >> (i & 7)) & 1; }
    inline void setBit(int i) { bmp[i >> 3] |= (uint8_t)(1u << (i & 7)); }
};
static UdpSlot gSlots[kUdpSlots];
static sockaddr_in gSenderAddr = {};
static bool gHasSenderAddr = false;
static bool gUdpHasSeq = false, gUdpWaitKey = false;
static uint32_t gUdpNextSeq = 0;
static uint64_t gUdpGapSince = 0, gUdpLastKeyReq = 0;
static uint64_t gDecFrames = 0, gDecBytes = 0, gUdpFrames = 0, gUdpDrops = 0, gUdpNacks = 0, gUdpRetx = 0, gUdpKeyReqs = 0;

// ---------------------------------------------------------------- VideoToolbox decoder
static __strong AVSampleBufferDisplayLayer* gDecodeLayer = nil;
static CMVideoFormatDescriptionRef gFormatDesc = nullptr;     // 压缩流格式（H.264 avcC / HEVC hvcC 参数集）
static CMVideoFormatDescriptionRef gImageDesc = nullptr;      // HEVC HDR：带 BT.2020/PQ 色彩扩展的 10-bit 未压缩帧描述
static VTDecompressionSessionRef gVtSession = nullptr;
static int gDecW = 0, gDecH = 0, gDecFps = 60;
static std::vector<uint8_t> gHevcVps, gHevcSps, gHevcPps;

static void Log(const char* fmt, ...);

// 切换显示层的动态范围模式：HDR 流且开关打开时启用 EDR；否则由 CoreAnimation 做 SDR 色调映射。
static void ApplyLayerHdrMode(bool hdrStream, bool hdrEnabled) {
    bool useEdr = hdrStream && hdrEnabled;
    dispatch_async(dispatch_get_main_queue(), ^{
        AVSampleBufferDisplayLayer* layer = gLayer;
        if (!layer) return;
        if (@available(macOS 26.0, *)) {
            layer.preferredDynamicRange = useEdr ? CADynamicRangeHigh : CADynamicRangeStandard;
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            layer.wantsExtendedDynamicRangeContent = useEdr;
#pragma clang diagnostic pop
        }
        layer.backgroundColor = CGColorCreateGenericRGB(0, 0, 0, 1);
    });
}

static void DestroyDecoder() {
    if (gVtSession) { VTDecompressionSessionInvalidate(gVtSession); CFRelease(gVtSession); gVtSession = nullptr; }
    if (gFormatDesc) { CFRelease(gFormatDesc); gFormatDesc = nullptr; }
    if (gImageDesc) { CFRelease(gImageDesc); gImageDesc = nullptr; }
    gHevcVps.clear(); gHevcSps.clear(); gHevcPps.clear();
    gGotConfig = false;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gLayer) { [gLayer flush]; gLayer.hidden = NO; }
        if (gStatusLabel) { gStatusLabel.hidden = NO; gStatusLabel.stringValue = @"等待 Windows 投屏…（Esc 退出）"; }
    });
}

static void EnqueueDecodedImage(CVImageBufferRef imageBuffer, CMTime pts, CMTime dur) {
    if (!imageBuffer) return;
    CMVideoFormatDescriptionRef imgDesc = nullptr;
    OSType pf = CVPixelBufferGetPixelFormatType(imageBuffer);
    if (gImageDesc && pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) {
        // HEVC HDR：使用带 BT.2020 / SMPTE ST 2084 (PQ) 色彩扩展的格式描述，CoreAnimation 才会按 HDR 解释并触发 EDR
        imgDesc = gImageDesc;
        CFRetain(imgDesc);
    } else if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, imageBuffer, &imgDesc) != noErr || !imgDesc) {
        return;
    }
    CMSampleTimingInfo timing = { dur, pts, kCMTimeInvalid };
    CMSampleBufferRef sb = nullptr;
    OSStatus st = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, imageBuffer, imgDesc, &timing, &sb);
    CFRelease(imgDesc);
    if (st != noErr || !sb) return;
    NSDictionary* att = @{ (__bridge NSString*)kCMSampleAttachmentKey_DisplayImmediately: @YES };
    CMSetAttachments(sb, (__bridge CFDictionaryRef)att, kCMAttachmentMode_ShouldPropagate);
    CFRetain(sb);
    dispatch_async(dispatch_get_main_queue(), ^{
        AVSampleBufferDisplayLayer* layer = gDecodeLayer ? gDecodeLayer : gLayer;
        if (layer) {
            if (layer.status == AVQueuedSampleBufferRenderingStatusFailed) [layer flush];
            [layer enqueueSampleBuffer:sb];
        }
        if (gUiFirstFrame.exchange(1) == 0 && gStatusLabel) gStatusLabel.hidden = YES;
        CFRelease(sb);
    });
}

static bool InitDecoder(int w, int h, int fps, const uint8_t* avcC, size_t avcLen) {
    DestroyDecoder();
    if (avcLen < 7) { Log("avcC too short (%zu)", avcLen); return false; }
    size_t pos = 5;
    int numSps = avcC[pos++] & 0x1F;
    std::vector<const uint8_t*> spsPtrs; std::vector<size_t> spsSizes;
    std::vector<const uint8_t*> ppsPtrs; std::vector<size_t> ppsSizes;
    for (int i = 0; i < numSps && pos + 2 <= avcLen; i++) {
        size_t len = ((size_t)avcC[pos] << 8) | avcC[pos + 1]; pos += 2;
        if (pos + len > avcLen) break;
        spsPtrs.push_back(avcC + pos); spsSizes.push_back(len); pos += len;
    }
    if (pos >= avcLen) return false;
    int numPps = avcC[pos++];
    for (int i = 0; i < numPps && pos + 2 <= avcLen; i++) {
        size_t len = ((size_t)avcC[pos] << 8) | avcC[pos + 1]; pos += 2;
        if (pos + len > avcLen) break;
        ppsPtrs.push_back(avcC + pos); ppsSizes.push_back(len); pos += len;
    }
    if (spsPtrs.empty() || ppsPtrs.empty()) { Log("avcC missing SPS/PPS"); return false; }
    std::vector<const uint8_t*> paramSets;
    std::vector<size_t> paramSizes;
    for (size_t i = 0; i < spsPtrs.size(); i++) { paramSets.push_back(spsPtrs[i]); paramSizes.push_back(spsSizes[i]); }
    for (size_t i = 0; i < ppsPtrs.size(); i++) { paramSets.push_back(ppsPtrs[i]); paramSizes.push_back(ppsSizes[i]); }
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault,
        paramSets.size(), paramSets.data(), paramSizes.data(), 4, &gFormatDesc);
    if (st != noErr || !gFormatDesc) { Log("CreateFromH264ParameterSets failed %d", (int)st); return false; }

    NSDictionary* decoderSpec = @{
        (__bridge NSString*)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: @YES
    };
    NSDictionary* destAttrs = @{
        (__bridge NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    st = VTDecompressionSessionCreate(kCFAllocatorDefault, gFormatDesc, (__bridge CFDictionaryRef)decoderSpec,
                                      (__bridge CFDictionaryRef)destAttrs, nullptr, &gVtSession);
    if (st != noErr || !gVtSession) {
        Log("VTDecompressionSessionCreate hw failed %d, retry default", (int)st);
        st = VTDecompressionSessionCreate(kCFAllocatorDefault, gFormatDesc, nullptr,
                                          (__bridge CFDictionaryRef)destAttrs, nullptr, &gVtSession);
        if (st != noErr || !gVtSession) { Log("VTDecompressionSessionCreate failed %d", (int)st); return false; }
    }
    gDecW = w; gDecH = h; gDecFps = fps > 0 ? fps : 60;
    gGotConfig = true;
    gUiFirstFrame.store(0);
    Log("CFG %dx%d@%d H.264 avcC=%zu decoder ready (VideoToolbox)", w, h, fps, avcLen);
    return true;
}

// HEVC Main10 10-bit 解码器：参数集从关键帧 Annex-B 中提取（VPS/SPS/PPS），输出 10-bit x420。
static bool InitHEVCDecoder(int w, int h, int fps) {
    if (gHevcVps.empty() || gHevcSps.empty() || gHevcPps.empty()) return false;
    if (gVtSession) { VTDecompressionSessionInvalidate(gVtSession); CFRelease(gVtSession); gVtSession = nullptr; }
    if (gFormatDesc) { CFRelease(gFormatDesc); gFormatDesc = nullptr; }
    if (gImageDesc) { CFRelease(gImageDesc); gImageDesc = nullptr; }

    const uint8_t* ps[3] = { gHevcVps.data(), gHevcSps.data(), gHevcPps.data() };
    size_t psSize[3] = { gHevcVps.size(), gHevcSps.size(), gHevcPps.size() };
    NSDictionary* ext = @{
        (__bridge NSString*)kCMFormatDescriptionExtension_ColorPrimaries: (__bridge NSString*)kCMFormatDescriptionColorPrimaries_ITU_R_2020,
        (__bridge NSString*)kCMFormatDescriptionExtension_TransferFunction: (__bridge NSString*)kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
        (__bridge NSString*)kCMFormatDescriptionExtension_YCbCrMatrix: (__bridge NSString*)kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
    };
    OSStatus st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault, 3, ps, psSize, 4,
                                                                      (__bridge CFDictionaryRef)ext, &gFormatDesc);
    if (st != noErr || !gFormatDesc) { Log("CreateFromHEVCParameterSets failed %d", (int)st); return false; }

    // 未压缩 10-bit HDR 帧描述：显式携带 BT.2020 + PQ，确保 AVSampleBufferDisplayLayer 按 EDR 渲染
    if (CMVideoFormatDescriptionCreate(kCFAllocatorDefault,
                                       kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                       (int32_t)w, (int32_t)h,
                                       (__bridge CFDictionaryRef)ext, &gImageDesc) != noErr) {
        gImageDesc = nullptr;
    }
    NSDictionary* decoderSpec = @{
        (__bridge NSString*)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: @YES
    };
    NSDictionary* destAttrs = @{
        (__bridge NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
        (__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    st = VTDecompressionSessionCreate(kCFAllocatorDefault, gFormatDesc, (__bridge CFDictionaryRef)decoderSpec,
                                      (__bridge CFDictionaryRef)destAttrs, nullptr, &gVtSession);
    if (st != noErr || !gVtSession) {
        Log("VTDecompressionSessionCreate HEVC hw failed %d, retry default", (int)st);
        st = VTDecompressionSessionCreate(kCFAllocatorDefault, gFormatDesc, nullptr,
                                          (__bridge CFDictionaryRef)destAttrs, nullptr, &gVtSession);
        if (st != noErr || !gVtSession) { Log("VTDecompressionSessionCreate HEVC failed %d", (int)st); return false; }
    }
    gDecW = w; gDecH = h; gDecFps = fps > 0 ? fps : 60;
    gGotConfig = true;
    gUiFirstFrame.store(0);
    Log("CFG %dx%d@%d HEVC Main10 hdr=%d decoder ready (VideoToolbox, 10-bit x420, VPS=%zu SPS=%zu PPS=%zu)",
        w, h, fps, (int)gCfgHdr, gHevcVps.size(), gHevcSps.size(), gHevcPps.size());
    return true;
}

// 拆分 Annex-B NAL 单元（支持 3/4 字节起始码，去掉尾部填充 0）
static void SplitAnnexBNals(const uint8_t* data, size_t len,
                            std::vector<std::pair<const uint8_t*, size_t>>& nals) {
    nals.clear();
    size_t i = 0;
    while (i + 3 <= len) {
        size_t scLen = 0;
        if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) scLen = 3;
        else if (i + 3 < len && data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1) scLen = 4;
        if (!scLen) { i++; continue; }
        size_t ns = i + scLen;
        size_t j = ns;
        bool found = false;
        while (j + 2 < len) {
            if (data[j] == 0 && data[j + 1] == 0) {
                if (data[j + 2] == 1) { found = true; break; }
                if (j + 3 < len && data[j + 2] == 0 && data[j + 3] == 1) { found = true; break; }
            }
            j++;
        }
        size_t ne = found ? j : len;
        size_t n = ne > ns ? ne - ns : 0;
        while (n > 0 && data[ns + n - 1] == 0) n--;
        if (n > 0) nals.emplace_back(data + ns, n);
        i = ne;
    }
}

static bool SubmitAVCCSample(const std::vector<uint8_t>& avcc, uint64_t ptsUs) {
    if (avcc.empty() || !gVtSession || !gFormatDesc) return false;
    size_t sz = avcc.size();
    void* mem = malloc(sz);
    if (!mem) return false;
    memcpy(mem, avcc.data(), sz);
    CMBlockBufferRef bb = nullptr;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, mem, sz, kCFAllocatorMalloc, nullptr, 0, sz, kCMBlockBufferAssureMemoryNowFlag, &bb) != noErr || !bb) {
        free(mem); return false;
    }
    CMTime pts = CMTimeMake((int64_t)ptsUs, 1000000);
    CMTime dur = CMTimeMake(1, gDecFps);
    CMSampleTimingInfo timing = { dur, pts, kCMTimeInvalid };
    size_t sampleSize = sz;
    CMSampleBufferRef sb = nullptr;
    OSStatus st = CMSampleBufferCreate(kCFAllocatorDefault, bb, true, nullptr, nullptr, gFormatDesc, 1, 1, &timing, 1, &sampleSize, &sb);
    CFRelease(bb);
    if (st != noErr || !sb) return false;
    VTDecodeFrameFlags flags = kVTDecodeFrame_EnableAsynchronousDecompression;
    VTDecompressionSessionDecodeFrameWithOutputHandler(gVtSession, sb, flags, nullptr,
        ^(OSStatus status, VTDecodeInfoFlags infoFlags, CVImageBufferRef imageBuffer, CMTime presentationTimeStamp, CMTime presentationDuration) {
            (void)infoFlags;
            if (status != noErr || !imageBuffer) return;
            CMTime p = CMTIME_IS_VALID(presentationTimeStamp) ? presentationTimeStamp : pts;
            CMTime d = CMTIME_IS_VALID(presentationDuration) && presentationDuration.value > 0 ? presentationDuration : dur;
            EnqueueDecodedImage(imageBuffer, p, d);
        });
    CFRelease(sb);
    return true;
}

static void DecodeAnnexBHEVC(const uint8_t* data, size_t len, uint64_t ptsUs) {
    std::vector<std::pair<const uint8_t*, size_t>> nals;
    SplitAnnexBNals(data, len, nals);
    if (nals.empty()) return;

    bool sawParam = false;
    for (auto& kv : nals) {
        const uint8_t* p = kv.first; size_t n = kv.second;
        if (n < 2) continue;
        int type = (p[0] >> 1) & 0x3F;
        if (type == 32) { gHevcVps.assign(p, p + n); sawParam = true; }
        else if (type == 33) { gHevcSps.assign(p, p + n); sawParam = true; }
        else if (type == 34) { gHevcPps.assign(p, p + n); sawParam = true; }
    }
    if (!gGotConfig) {
        if (!gHevcVps.empty() && !gHevcSps.empty() && !gHevcPps.empty()) {
            if (!InitHEVCDecoder(gCfgW, gCfgH, gCfgFps)) return;
        } else {
            if (sawParam) Log("HEVC: received partial parameter sets (VPS=%zu SPS=%zu PPS=%zu), waiting for keyframe…",
                              gHevcVps.size(), gHevcSps.size(), gHevcPps.size());
            return;
        }
    }
    // Annex-B -> AVCC：剔除参数集(32/33/34)与 AUD(35)，只保留图像 NAL（VCL/SEI 等）
    std::vector<uint8_t> avcc;
    avcc.reserve(len + 64);
    for (auto& kv : nals) {
        const uint8_t* p = kv.first; size_t n = kv.second;
        if (n < 2) continue;
        int type = (p[0] >> 1) & 0x3F;
        if (type == 32 || type == 33 || type == 34 || type == 35) continue;
        uint8_t hdr[4] = { (uint8_t)(n >> 24), (uint8_t)(n >> 16), (uint8_t)(n >> 8), (uint8_t)n };
        avcc.insert(avcc.end(), hdr, hdr + 4);
        avcc.insert(avcc.end(), p, p + n);
    }
    if (avcc.empty()) return;
    if (SubmitAVCCSample(avcc, ptsUs)) {
        gDecFrames++;
        gDecBytes += len + 24;
    }
}

static void DecodeAnnexB(const uint8_t* data, size_t len, uint64_t ptsUs) {
    if (!gStreamConfigured || len < 4) return;
    if (gCfgCodec == 1) { DecodeAnnexBHEVC(data, len, ptsUs); return; }
    if (!gGotConfig || !gVtSession || !gFormatDesc) return;
    // Annex-B -> AVCC（4 字节长度前缀）
    std::vector<uint8_t> avcc;
    avcc.reserve(len + 64);
    size_t i = 0;
    while (i + 3 < len) {
        if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) {
            size_t ns = i + 3;
            if (ns >= len) break;
            size_t j = ns + 1;
            while (j + 3 < len) {
                if (data[j] == 0 && data[j + 1] == 0 && data[j + 2] == 1) break;
                if (j + 4 <= len && data[j] == 0 && data[j + 1] == 0 && data[j + 2] == 0 && data[j + 3] == 1) break;
                j++;
            }
            if (j + 3 >= len) j = len;
            size_t n = j - ns;
            if (n > 0) {
                uint8_t hdr[4] = { (uint8_t)(n >> 24), (uint8_t)(n >> 16), (uint8_t)(n >> 8), (uint8_t)n };
                avcc.insert(avcc.end(), hdr, hdr + 4);
                avcc.insert(avcc.end(), data + ns, data + ns + n);
            }
            i = j;
        } else i++;
    }
    if (avcc.empty()) return;
    if (SubmitAVCCSample(avcc, ptsUs)) {
        gDecFrames++;
        gDecBytes += len + 24;
    }
}
// ---------------------------------------------------------------- UDP video transport
static void UdpSendToSender(const uint8_t* pkt, int len) {
    if (gUdpFd < 0 || !gHasSenderAddr) return;
    sendto(gUdpFd, pkt, (size_t)len, 0, (struct sockaddr*)&gSenderAddr, sizeof(gSenderAddr));
}
static void UdpRequestKey() {
    uint64_t now = NowMs();
    if (now - gUdpLastKeyReq < 30) return;
    gUdpLastKeyReq = now;
    uint8_t pkt[8]; memcpy(pkt, "DCK1", 4); uint32_t s = gUdpNextSeq; memcpy(pkt + 4, &s, 4);
    UdpSendToSender(pkt, 8);
    gUdpKeyReqs++;
}
static void UdpSendNack(UdpSlot& s) {
    uint8_t pkt[12 + 256 * 2];
    int count = 0, off = 12;
    for (int i = 0; i < (int)s.fragCount && count < 256; i++) {
        if (s.bit(i)) continue;
        uint16_t v = (uint16_t)i; memcpy(pkt + off, &v, 2); off += 2; count++;
    }
    if (count == 0) return;
    memcpy(pkt, "DCN1", 4);
    uint32_t seq = s.seq; memcpy(pkt + 4, &seq, 4);
    uint16_t c = (uint16_t)count; memcpy(pkt + 8, &c, 2); pkt[10] = pkt[11] = 0;
    UdpSendToSender(pkt, off);
    s.nackRounds++;
    gUdpNacks += (uint64_t)count;
    s.nackSent += (uint32_t)count;
}
static void UdpSendNackAll(uint32_t seq) {
    uint8_t pkt[12]; memcpy(pkt, "DCN1", 4); memcpy(pkt + 4, &seq, 4);
    uint16_t c = 0xFFFF; memcpy(pkt + 8, &c, 2); pkt[10] = pkt[11] = 0;
    UdpSendToSender(pkt, 12);
    gUdpNacks++;
}
static void ResetUdpState() {
    for (int i = 0; i < kUdpSlots; i++) {
        UdpSlot& s = gSlots[i];
        s.used = s.complete = false;
        if (s.data.capacity() > 1024 * 1024) std::vector<uint8_t>().swap(s.data);
        s.data.clear(); s.bmp.clear();
    }
    gHasSenderAddr = false;
    gUdpHasSeq = false; gUdpWaitKey = false; gUdpNextSeq = 0;
    gUdpGapSince = 0; gUdpLastKeyReq = 0;
}
static void HandleUdpDatagram(const uint8_t* p, int n, const sockaddr_in& from) {
    if (n < 18 || memcmp(p, "DCV1", 4) != 0) return;
    if (!gHasSenderAddr || gSenderAddr.sin_port != from.sin_port || gSenderAddr.sin_addr.s_addr != from.sin_addr.s_addr) {
        gSenderAddr = from; gSenderAddr.sin_family = AF_INET; gHasSenderAddr = true;
    }
    uint8_t flags = p[4];
    uint16_t fragIdx = rd16(p + 6), fragCount = rd16(p + 8);
    uint32_t seq = rd32(p + 10), frameLen = rd32(p + 14);
    if (fragCount == 0 || fragCount > 8192 || fragIdx >= fragCount || frameLen > kUdpMaxFrame || frameLen < 24) return;
    if (gUdpHasSeq && (int32_t)(seq - gUdpNextSeq) < 0) return;
    uint64_t now = NowMs();
    UdpSlot& s = gSlots[seq % kUdpSlots];
    if (s.used && s.seq != seq) {
        if ((int32_t)(seq - s.seq) < 0) return;
        if (!s.complete) gUdpDrops++;
        s.used = false;
    }
    if (!s.used) {
        s.used = true; s.complete = false; s.key = (flags & 1) != 0;
        s.seq = seq; s.frameLen = frameLen; s.fragCount = fragCount; s.got = 0;
        s.firstTick = now; s.lastNackTick = 0; s.nackSent = 0; s.nackRounds = 0;
        if (s.data.size() != frameLen) s.data.resize(frameLen);
        size_t nb = (fragCount + 7) / 8;
        if (s.bmp.size() != nb) s.bmp.resize(nb);
        memset(s.bmp.data(), 0, nb);
    }
    int payLen = n - 18;
    size_t off = (size_t)fragIdx * kUdpChunk;
    if (off >= frameLen) return;
    if (off + payLen > frameLen) payLen = (int)(frameLen - off);
    memcpy(s.data.data() + off, p + 18, payLen);
    if (flags & 2) gUdpRetx++;
    if (s.bit(fragIdx)) { /* dup */ }
    else { s.setBit(fragIdx); s.got++; }
    if (s.got == s.fragCount) { s.complete = true; return; }
    // 注意：收包阶段不做即时 NACK。分片是分批节流发送的（一帧 3–18ms 才发完），
    // 看到序号靠后的分片先到就立刻 NACK 会把“还在路上的分片”误判为丢失，
    // 造成重传风暴并拖垮发送端帧率。统一交给 UdpTick 在宽限期后按真实缺失补发。
}
static void UdpTick() {
    if (gClientFd < 0) return;
    uint64_t now = NowMs();
    for (int i = 0; i < kUdpSlots; i++) {
        UdpSlot& s = gSlots[i];
        if (!s.used || s.complete) continue;
        uint64_t ttl = s.key ? 350 : 60;
        if (now - s.firstTick >= ttl) { s.used = false; gUdpDrops++; continue; }
        uint8_t maxRounds = s.key ? 3 : 2;
        // 关键帧可达 300 分片，节流发送约 40–80ms；宽限必须覆盖整帧发送时间，否则会误判大量在途分片
        uint64_t grace = s.key ? 90 : 16;
        if (now - s.firstTick >= grace && s.nackRounds < maxRounds && now - s.lastNackTick >= 14) {
            s.lastNackTick = now;
            UdpSendNack(s);
        }
    }
    if (!gStreamConfigured) return;
    if (gUdpHasSeq) {
        for (int i = 0; i < kUdpSlots; i++) {
            UdpSlot& t = gSlots[i];
            if (t.used && t.seq != gUdpNextSeq && (int32_t)(t.seq - gUdpNextSeq) < 0) t.used = false;
        }
    }
    if (!gUdpHasSeq) {
        int best = -1;
        for (int i = 0; i < kUdpSlots; i++) {
            UdpSlot& t = gSlots[i];
            if (t.used && t.complete && (best < 0 || (int32_t)(t.seq - gSlots[best].seq) < 0)) best = i;
        }
        if (best < 0) return;
        gUdpNextSeq = gSlots[best].seq;
        gUdpHasSeq = true;
        gUdpWaitKey = !gSlots[best].key;
        Log("udp start: first complete seq=%u key=%d frags=%u", gUdpNextSeq, (int)gSlots[best].key, (unsigned)gSlots[best].fragCount);
    }
    for (;;) {
        UdpSlot& s = gSlots[gUdpNextSeq % kUdpSlots];
        bool haveThis = s.used && s.seq == gUdpNextSeq && s.complete;
        if (!haveThis && gUdpWaitKey) {
            if (s.used && s.seq == gUdpNextSeq) {
                if (!s.key) { s.used = false; gUdpNextSeq++; gUdpGapSince = 0; continue; }
            } else {
                int best = -1;
                for (int i = 0; i < kUdpSlots; i++) {
                    UdpSlot& t = gSlots[i];
                    if (!t.used) continue;
                    if ((int32_t)(t.seq - gUdpNextSeq) <= 0) continue;
                    if (best < 0 || (int32_t)(t.seq - gSlots[best].seq) < 0) best = i;
                }
                if (best < 0) break;
                gUdpNextSeq = gSlots[best].seq;
                gUdpGapSince = 0;
                continue;
            }
        }
        if (haveThis) {
            gUdpGapSince = 0;
            if (gUdpWaitKey && !s.key) { s.used = false; gUdpNextSeq++; continue; }
            gUdpWaitKey = false;
            if (s.data.size() >= 24 && !memcmp(s.data.data(), "DCF1", 4)) {
                uint64_t pts = rd64(s.data.data() + 8);
                uint32_t ln = rd32(s.data.data() + 20);
                if (24 + (size_t)ln <= s.data.size()) {
                    DecodeAnnexB(s.data.data() + 24, ln, pts);
                }
            }
            gUdpFrames++;
            s.used = false; gUdpNextSeq++;
            break;
        }
        bool newerComplete = false;
        for (int i = 0; i < kUdpSlots; i++) {
            UdpSlot& t = gSlots[i];
            if (t.used && t.complete && (int32_t)(t.seq - gUdpNextSeq) > 0) { newerComplete = true; break; }
        }
        if (!newerComplete) { gUdpGapSince = 0; break; }
        if (gUdpGapSince == 0) {
            gUdpGapSince = now;
            if (!(s.used && s.seq == gUdpNextSeq)) UdpSendNackAll(gUdpNextSeq);
            break;
        }
        // 等重传：60fps 下帧间隔 16.7ms，宽限必须大于一帧，否则上一帧还在重传就被跳过（触发无谓关键帧请求）
        uint64_t grace = (gUdpWaitKey && s.used && s.seq == gUdpNextSeq && s.key) ? 200 : 30;
        if (now - gUdpGapSince < grace) break;
        uint64_t lastNackAt = (s.used && s.seq == gUdpNextSeq) ? s.lastNackTick : 0;
        if (lastNackAt && now - lastNackAt < 12) break;
        uint32_t skipSeq = gUdpNextSeq;
        int skipGot = -1, skipFrags = 0, skipKey = 0;
        if (s.used && s.seq == skipSeq) {
            skipGot = (int)s.got; skipFrags = (int)s.fragCount; skipKey = s.key ? 1 : 0;
            s.used = false;
        }
        Log("udp skip seq=%u age=%llums slot=%d got=%d/%d key=%d", skipSeq, (unsigned long long)(now - gUdpGapSince), s.used ? 1 : 0, skipGot, skipFrags, skipKey);
        gUdpDrops++;
        gUdpWaitKey = true;
        UdpRequestKey();
        gUdpNextSeq++;
        gUdpGapSince = 0;
    }
}

// ---------------------------------------------------------------- TCP protocol
static void ResetReceiver(const char* why) {
    Log("client disconnected (%s)", why);
    if (gClientFd >= 0) { close(gClientFd); gClientFd = -1; }
    gRx.clear(); gRxOff = 0;
    ResetUdpState();
    DestroyDecoder();
    gStreamConfigured = false; gCfgCodec = 0; gCfgHdr = false;
    ApplyLayerHdrMode(false, false);
    HideReceiverWindow();
    SetStatus(@"等待 Windows 投屏…（Esc 退出）", YES);
}

static void ParseTcpMessages() {
    for (;;) {
        size_t avail = gRx.size() - gRxOff;
        if (avail < 4) return;
        const uint8_t* p = gRx.data() + gRxOff;
        if (!memcmp(p, "DCC1", 4)) {
            if (avail < 16) return;
            int w = rd16(p + 4), h = rd16(p + 6), fps = rd16(p + 8);
            int codec = p[10];              // v1.7：0=H.264 8-bit，1=HEVC Main10（旧版发送端保留字节为 0）
            int flags = p[11];              // bit0=HDR10/PQ
            uint32_t ln = rd32(p + 12);
            if (avail < 16 + (size_t)ln) return;
            gStreamConfigured = false;
            gCfgW = w; gCfgH = h; gCfgFps = fps > 0 ? fps : 60;
            gCfgCodec = codec; gCfgHdr = (flags & 1) != 0;
            if (codec == 0) {
                ApplyLayerHdrMode(false, false);
                gStreamConfigured = InitDecoder(w, h, fps, p + 16, ln);
                if (!gStreamConfigured) Log("[!] H.264 decoder init failed; stream ignored");
            } else if (codec == 1) {
                DestroyDecoder();   // 清掉旧会话与旧参数集，解码器等关键帧中的 VPS/SPS/PPS 到达后再创建
                gStreamConfigured = true;
                ApplyLayerHdrMode(gCfgHdr, gHdrEnabled);
                bool useEdr = gCfgHdr && gHdrEnabled;
                if (gCfgHdr && gHdrEnabled && !gHdrScreenAvailable)
                    Log("[!] HDR stream requested, but current display has no EDR headroom (SDR display); CoreAnimation will tone-map to SDR");
                Log("CFG %dx%d@%d codec=HEVC Main10 hdr=%d presentation=%s (waiting for VPS/SPS/PPS in keyframe)",
                    w, h, fps, (int)gCfgHdr, useEdr ? "HDR/EDR" : "SDR(tone-mapped)");
            } else {
                DestroyDecoder();
                Log("[!] unsupported codec=%d in DCC1; stream ignored", codec);
            }
            gRxOff += 16 + ln;
        } else if (!memcmp(p, "DCF1", 4)) {
            if (avail < 24) return;
            uint64_t pts = rd64(p + 8);
            uint32_t ln = rd32(p + 20);
            if (avail < 24 + (size_t)ln) return;
            if (gStreamConfigured) DecodeAnnexB(p + 24, ln, pts);
            gRxOff += 24 + ln;
        } else if (!memcmp(p, "DCI1", 4)) {
            if (avail < 16) return;
            uint32_t ln = rd32(p + 12);
            if (avail < 16 + (size_t)ln) return;
            gRxOff += 16 + ln;
        } else {
            Log("protocol desync: %02X %02X %02X %02X", p[0], p[1], p[2], p[3]);
            ResetReceiver("desync");
            return;
        }
        if (gRxOff > 0 && (gRxOff == gRx.size() || gRxOff > 1024 * 1024)) {
            gRx.erase(gRx.begin(), gRx.begin() + gRxOff);
            gRxOff = 0;
        }
    }
}

static void HandleTcpReadable() {
    uint8_t buf[65536];
    for (;;) {
        ssize_t n = recv(gClientFd, buf, sizeof(buf), 0);
        if (n > 0) {
            gRx.insert(gRx.end(), buf, buf + n);
            if (gRx.size() > 16 * 1024 * 1024) { ResetReceiver("rx overflow"); return; }
            ParseTcpMessages();
            if (gClientFd < 0) return;
            if (n < (ssize_t)sizeof(buf)) break;
        } else if (n == 0) { ResetReceiver("peer closed"); return; }
        else {
            if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) break;
            ResetReceiver("recv error"); return;
        }
    }
}

static std::string BuildDiscoveryJson(const std::string& ipOverride = "") {
    uint32_t count = 0; CGGetActiveDisplayList(0, nullptr, &count);
    std::string model = SysctlStr("hw.model");
    char j[1024];
    snprintf(j, sizeof(j),
        "{\"v\":1,\"app\":\"DuoCast Mac\",\"ver\":\"1.11.0\",\"id\":\"%s\",\"name\":\"%s\",\"model\":\"%s\","
        "\"ip\":\"%s\",\"port\":%d,\"discoverPort\":%d,\"width\":%d,\"height\":%d,\"refresh\":%d,\"monitors\":%u,"
        "\"gpu\":\"%s\",\"hwdec\":true,\"busy\":%s,"
        "\"hdr\":true,\"hdrEnabled\":%s,\"hdrDisplay\":%s,\"hdrMaxNits\":%.0f,\"hdrCodecs\":\"hevc-main10\",\"dv\":false}",
        DeviceId().c_str(), JsonEsc(HostName()).c_str(), JsonEsc(model).c_str(),
        (ipOverride.empty() ? LocalIPv4() : ipOverride).c_str(), gPort, gDiscoverPort,
        (int)CGDisplayPixelsWide(CGMainDisplayID()), (int)CGDisplayPixelsHigh(CGMainDisplayID()), MainDisplayRefresh(),
        count > 0 ? count : 1, JsonEsc(GpuName()).c_str(), gClientFd >= 0 ? "true" : "false",
        gHdrEnabled ? "true" : "false", gHdrScreenAvailable ? "true" : "false", gHdrPeakNits);
    return std::string(j);
}

// ---------------------------------------------------------------- network thread
static bool SetupSockets() {
    gListenFd = socket(AF_INET, SOCK_STREAM, 0);
    if (gListenFd < 0) { Log("tcp socket failed: %s", strerror(errno)); return false; }
    int one = 1; setsockopt(gListenFd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    sockaddr_in sa = {}; sa.sin_family = AF_INET; sa.sin_addr.s_addr = htonl(INADDR_ANY); sa.sin_port = htons((uint16_t)gPort);
    if (bind(gListenFd, (sockaddr*)&sa, sizeof(sa)) != 0) { Log("tcp bind(%d) failed: %s", gPort, strerror(errno)); return false; }
    if (listen(gListenFd, 4) != 0) { Log("tcp listen failed: %s", strerror(errno)); return false; }
    fcntl(gListenFd, F_SETFL, fcntl(gListenFd, F_GETFL, 0) | O_NONBLOCK);

    gUdpFd = socket(AF_INET, SOCK_DGRAM, 0);
    if (gUdpFd < 0) { Log("udp socket failed"); return false; }
    setsockopt(gUdpFd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    setsockopt(gUdpFd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
    int rcv = 4 * 1024 * 1024; setsockopt(gUdpFd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv));
    if (bind(gUdpFd, (sockaddr*)&sa, sizeof(sa)) != 0) { Log("udp bind(%d) failed: %s", gPort, strerror(errno)); return false; }
    fcntl(gUdpFd, F_SETFL, fcntl(gUdpFd, F_GETFL, 0) | O_NONBLOCK);

    gDiscFd = gDiscoveryDisabled ? -1 : socket(AF_INET, SOCK_DGRAM, 0);
    if (gDiscoveryDisabled) {
        Log("discovery responder disabled (--no-discover)");
    } else if (gDiscFd >= 0) {
        setsockopt(gDiscFd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        setsockopt(gDiscFd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
        sockaddr_in da = sa; da.sin_port = htons((uint16_t)gDiscoverPort);
        if (bind(gDiscFd, (sockaddr*)&da, sizeof(da)) != 0) {
            Log("discovery bind udp:%d failed: %s (auto-discovery disabled)", gDiscoverPort, strerror(errno));
            close(gDiscFd); gDiscFd = -1;
        } else {
            fcntl(gDiscFd, F_SETFL, fcntl(gDiscFd, F_GETFL, 0) | O_NONBLOCK);
            Log("discovery responder listening on udp:%d (id=%s, name=%s, model=%s)", gDiscoverPort, DeviceId().c_str(), HostName().c_str(), SysctlStr("hw.model").c_str());
        }
    }
    Log("listening on port %d (TCP + UDP video)", gPort);
    return true;
}

static void NetworkThread() {
    if (!SetupSockets()) { gQuit.store(1); return; }
    uint64_t lastStat = NowMs(), lastFrames = 0, lastBytes = 0;
    while (!gQuit.load()) {
        pollfd fds[4]; int nf = 0;
        fds[nf].fd = gListenFd; fds[nf].events = POLLIN; fds[nf].revents = 0; nf++;
        if (gClientFd >= 0) { fds[nf].fd = gClientFd; fds[nf].events = POLLIN; fds[nf].revents = 0; nf++; }
        fds[nf].fd = gUdpFd; fds[nf].events = POLLIN; fds[nf].revents = 0; nf++;
        if (gDiscFd >= 0) { fds[nf].fd = gDiscFd; fds[nf].events = POLLIN; fds[nf].revents = 0; nf++; }
        int pr = poll(fds, (nfds_t)nf, 2);
        if (pr > 0) {
            int idx = 0;
            if (fds[idx].revents & POLLIN) {
                sockaddr_in ca; socklen_t cl = sizeof(ca);
                int fd = accept(gListenFd, (sockaddr*)&ca, &cl);
                if (fd >= 0) {
                    if (gClientFd >= 0) ResetReceiver("replaced");
                    gClientFd = fd; gClientAddr = ca;
                    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
                    int nd = 1; setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nd, sizeof(nd));
                    uint8_t hello[6] = { 'D', 'C', 'U', '1', (uint8_t)(gPort & 0xFF), (uint8_t)((gPort >> 8) & 0xFF) };
                    send(fd, hello, 6, 0);
                    char ip[64] = {}; inet_ntop(AF_INET, &ca.sin_addr, ip, sizeof(ip));
                    Log("accepted %s:%d, sent DCU1 (udp port %d)", ip, ntohs(ca.sin_port), gPort);
                    ResetUdpState(); gRx.clear(); gRxOff = 0;
                    NSString* st = [NSString stringWithFormat:@"已连接 Windows (%s)，等待画面…", ip];
                    SetStatus(st, YES);
                    ShowReceiverWindow();
                }
            }
            idx++;
            if (gClientFd >= 0) {
                if (fds[idx].revents & (POLLIN | POLLHUP | POLLERR)) HandleTcpReadable();
                idx++;
            }
            if (fds[idx].revents & POLLIN) {
                uint8_t buf[2048];
                for (int k = 0; k < 512; k++) {
                    sockaddr_in from; socklen_t fl = sizeof(from);
                    ssize_t n = recvfrom(gUdpFd, buf, sizeof(buf), 0, (sockaddr*)&from, &fl);
                    if (n < 0) break;
                    if (n >= 4 && !memcmp(buf, "DCQ1", 4)) {
                        uint8_t r[6] = { 'D', 'C', 'U', '1', (uint8_t)(gPort & 0xFF), (uint8_t)((gPort >> 8) & 0xFF) };
                        sendto(gUdpFd, r, 6, 0, (sockaddr*)&from, fl);
                        continue;
                    }
                    if (gClientFd < 0 || from.sin_addr.s_addr != gClientAddr.sin_addr.s_addr) continue;
                    HandleUdpDatagram(buf, (int)n, from);
                }
            }
            idx++;
            if (gDiscFd >= 0 && (fds[idx].revents & POLLIN)) {
                uint8_t buf[2048];
                for (int k = 0; k < 32; k++) {
                    sockaddr_in from; socklen_t fl = sizeof(from);
                    ssize_t n = recvfrom(gDiscFd, buf, sizeof(buf), 0, (sockaddr*)&from, &fl);
                    if (n < 0) break;
                    if (n >= 5 && !memcmp(buf, "DCDQ1", 5)) {
                        std::string json = BuildDiscoveryJson(LocalIPv4ForPeer(from));
                        std::string pkt = "DCDR1" + json;
                        sendto(gDiscFd, pkt.data(), pkt.size(), 0, (sockaddr*)&from, fl);
                    }
                }
            }
        }
        UdpTick();
        uint64_t now = NowMs();
        if (now - lastStat >= 1000) {
            uint64_t fr = gDecFrames, by = gDecBytes;
            if (gClientFd >= 0) {
                Log("stat: dec=%llu fps=%llu mbps=%.1f udp_frames=%llu drops=%llu nack=%llu retx=%llu keyreq=%llu",
                    (unsigned long long)fr, (unsigned long long)(fr - lastFrames),
                    (double)(by - lastBytes) * 8.0 / 1e6,
                    (unsigned long long)gUdpFrames, (unsigned long long)gUdpDrops,
                    (unsigned long long)gUdpNacks, (unsigned long long)gUdpRetx, (unsigned long long)gUdpKeyReqs);
            }
            lastStat = now; lastFrames = fr; lastBytes = by;
        }
        if (gQuit.load()) {
            dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
        }
    }
}

@interface AppDelegate : NSObject <NSApplicationDelegate>
@end
@implementation AppDelegate
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender { (void)sender; return YES; }
- (void)applicationWillTerminate:(NSNotification*)notification {
    (void)notification;
    gQuit.store(1);
    if (gListenFd >= 0) close(gListenFd);
    if (gClientFd >= 0) close(gClientFd);
    if (gUdpFd >= 0) close(gUdpFd);
    if (gDiscFd >= 0) close(gDiscFd);
    DestroyDecoder();
}
@end

static void onSignal(int) { gQuit.store(1); }

int main(int argc, const char* argv[]) {
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--port") && i + 1 < argc) gPort = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--discover-port") && i + 1 < argc) gDiscoverPort = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--name") && i + 1 < argc) gFriendlyName = argv[++i];
        else if (!strcmp(argv[i], "--no-discover")) gDiscoveryDisabled = true;
        else if (!strcmp(argv[i], "--windowed")) gWindowed = true;
        else if (!strcmp(argv[i], "--fullscreen")) gWindowed = false;
        else if (!strcmp(argv[i], "--hdr")) gHdrEnabled = true;
    }
    signal(SIGTERM, onSignal);
    signal(SIGINT, onSignal);
    signal(SIGPIPE, SIG_IGN);

    @autoreleasepool {
        [NSApplication sharedApplication];
        AppDelegate* del = [[AppDelegate alloc] init];
        [NSApp setDelegate:del];
        SetupUI();
        gDecodeLayer = gLayer;
        Log("DuoCast macOS receiver starting: port=%d discover=%d name=%s mode=%s hdr=%d hdrDisplay=%d peak=%.0fnits",
            gPort, gDiscoverPort, HostName().c_str(), gWindowed ? "windowed" : "fullscreen",
            (int)gHdrEnabled, (int)gHdrScreenAvailable, gHdrPeakNits);
        std::thread net(NetworkThread);
        net.detach();
        [NSApp run];
        gQuit.store(1);
    }
    return 0;
}