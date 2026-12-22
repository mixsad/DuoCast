// duocast_receiver.cpp — DuoCast Windows 接收端 (DuoCast.exe)
//
// 功能：监听 TCP(默认 47777) → 接收 macOS 发送端的 H.264 码流 → Media Foundation 硬件/低延迟解码
//       → D3D11 NV12 着色器直接上屏（flip-model 无撕裂 swapchain）→ 同时把 Mac 发来的键鼠事件用 SendInput 注入
//
// 依赖：Windows 10 1803+ / Windows 11（自带 H.264 解码器 MFT）
// 编译：见 build.bat（MSVC 2022 + WinSDK）
//
// 用法：
//   DuoCast.exe                      窗口模式（默认）：后台等待，有连接后在主屏弹出 1280x800 可缩放窗口
//   DuoCast.exe --fullscreen         全屏显示在默认显示器上（启动即显示）
//   DuoCast.exe --monitor 1          指定显示器（全屏时生效）
//   DuoCast.exe --windowed           显式窗口模式（默认行为）
//   DuoCast.exe --port 47777         监听端口
//   DuoCast.exe --noinput            禁用键鼠注入

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <d3d10_1.h>
#include <d3d11.h>
#include <dxgi1_5.h>
#include <dxgi1_6.h>
#include <d3dcompiler.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <codecapi.h>
#include <wmcodecdsp.h>
#include <shellapi.h>
#include <wrl/client.h>
#include <vector>
#include <string>
#include <algorithm>
#include <cstdio>
#include <cstdarg>
#include <cstdint>
#include <cmath>
#include <thread>
#include <atomic>

#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "d3dcompiler.lib")
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mf.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "wmcodecdspuuid.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "gdi32.lib")
#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "advapi32.lib")

using Microsoft::WRL::ComPtr;

static FILE* gLog = nullptr;
static void Log(const char* fmt, ...) {
    if (!gLog) return;
    va_list ap; va_start(ap, fmt);
    SYSTEMTIME st; GetLocalTime(&st);
    fprintf(gLog, "[%02d:%02d:%02d.%03d] ", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds);
    vfprintf(gLog, fmt, ap);
    fprintf(gLog, "\n");
    fflush(gLog);
    va_end(ap);
}

// ---------------------------------------------------------------- utf8 / registry helpers (device identity & discovery)
static std::string WideToUtf8(const std::wstring& w) {
    if (w.empty()) return std::string();
    int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), nullptr, 0, nullptr, nullptr);
    if (n <= 0) return std::string();
    std::string s((size_t)n, '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), s.data(), n, nullptr, nullptr);
    return s;
}

static std::string JsonEsc(const std::string& s) {
    std::string o; o.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
            case '"': o += "\\\""; break;
            case '\\': o += "\\\\"; break;
            case '\n': o += "\\n"; break;
            case '\r': o += "\\r"; break;
            case '\t': o += "\\t"; break;
            default:
                if (c < 0x20) { char b[8]; snprintf(b, sizeof(b), "\\u%04x", c); o += b; }
                else o += (char)c;
        }
    }
    return o;
}

static std::string RegGetStr(HKEY root, const wchar_t* sub, const wchar_t* val) {
    wchar_t buf[512] = {}; DWORD cb = sizeof(buf); DWORD type = 0;
    if (RegGetValueW(root, sub, val, RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ, &type, buf, &cb) != ERROR_SUCCESS) return std::string();
    return WideToUtf8(buf);
}

// 稳定设备标识：对 Windows MachineGuid 做 FNV-1a 哈希，换 IP / 换网卡后依然不变
static std::string GetDeviceId() {
    static std::string cached;
    if (!cached.empty()) return cached;
    std::string guid = RegGetStr(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Cryptography", L"MachineGuid");
    if (guid.empty()) {
        char hn[256] = {}; gethostname(hn, sizeof(hn) - 1); guid = hn;
    }
    uint64_t h = 1469598103934665603ULL;
    for (unsigned char c : guid) { h ^= c; h *= 1099511628211ULL; }
    char b[32]; snprintf(b, sizeof(b), "win-%016llx", (unsigned long long)h);
    cached = b;
    return cached;
}

static std::string GetPcModel() {
    std::string man = RegGetStr(HKEY_LOCAL_MACHINE, L"HARDWARE\\DESCRIPTION\\System\\BIOS", L"SystemManufacturer");
    std::string prod = RegGetStr(HKEY_LOCAL_MACHINE, L"HARDWARE\\DESCRIPTION\\System\\BIOS", L"SystemProductName");
    std::string s;
    if (!prod.empty() && prod != "System Product Name" && prod != "To be filled by O.E.M.") {
        // 有些厂商把品牌写进了产品名，避免重复 "LENOVO LENOVO ..."
        if (!man.empty() && prod.find(man) == std::string::npos) s = man + " " + prod;
        else s = prod;
    } else if (!man.empty()) s = man;
    if (s.empty()) s = "Windows PC";
    return s;
}

static std::string GetLocalHostname() {
    wchar_t buf[256] = {}; DWORD n = 256;
    if (GetComputerNameW(buf, &n)) return WideToUtf8(buf);
    return "Windows";
}

// ---------------------------------------------------------------- protocol helpers
static inline uint16_t rd16(const uint8_t* p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static inline uint32_t rd32(const uint8_t* p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static inline uint64_t rd64(const uint8_t* p) { uint64_t v = 0; for (int i = 7; i >= 0; i--) v = (v << 8) | p[i]; return v; }

// ---------------------------------------------------------------- app state

// UDP 视频传输（DCV1）：大帧分片成 ~1200B 的 UDP 包，丢片由接收端 NACK 指定重传，避免 TCP 丢包等 RTO 的卡顿。
// 布局（小端）：'DCV1' | flags(1: bit0=关键帧, bit1=重传) | rsv(1) | fragIdx(u16) | fragCount(u16) | frameSeq(u32) | frameLen(u32) | 负载
static const int kUdpChunk = 1180;      // 每片负载字节数（+18 头 = 1198，UDP/IP 后 1226 < 1500 MTU）
static const int kUdpSlots = 64;
static const uint32_t kUdpMaxFrame = 8u * 1024 * 1024;

struct UdpSlot {
    bool used = false;
    bool complete = false;
    bool key = false;
    uint32_t seq = 0;
    uint32_t frameLen = 0;
    uint16_t fragCount = 0, got = 0;
    uint32_t nackSent = 0;
    uint64_t firstTick = 0, lastNackTick = 0;
    std::vector<uint8_t> data;
    std::vector<uint8_t> bmp;
    inline bool bit(int i) const { return (bmp[i >> 3] >> (i & 7)) & 1; }
    inline void setBit(int i) { bmp[i >> 3] |= (uint8_t)(1u << (i & 7)); }
};

struct App {
    HWND hwnd = nullptr;
    HINSTANCE inst = nullptr;
    HACCEL accel = nullptr;
    UINT winW = 1280, winH = 800;

    // D3D
    ComPtr<ID3D11Device> dev;
    ComPtr<ID3D11DeviceContext> ctx;
    ComPtr<IDXGISwapChain1> swap;
    ComPtr<ID3D11RenderTargetView> rtv;
    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps;          // SDR H.264：NV12 BT.709 → sRGB
    ComPtr<ID3D11PixelShader> psHdrPq;     // HDR 流 → HDR10 直出（P010 BT.2020/PQ → R10G10B10A2）
    ComPtr<ID3D11PixelShader> psHdrToSdr;  // HDR 流 → SDR 色调映射（P010 BT.2020/PQ → BT.709 sRGB）
    ComPtr<ID3D11SamplerState> sampler;
    ComPtr<ID3D11Texture2D> texY, texUV;
    ComPtr<ID3D11ShaderResourceView> srvY, srvUV;
    // HDR CPU 上传路径：P010 拆成 R16_UNORM 的 Y 与 R16G16_UNORM 的 UV 两张动态纹理
    ComPtr<ID3D11Texture2D> texP010Y, texP010UV;
    ComPtr<ID3D11ShaderResourceView> srvP010Y, srvP010UV;
    UINT texW = 0, texH = 0;
    UINT texP010W = 0, texP010H = 0;
    bool tearing = false;
    bool fullscreen = true;
    bool noInput = false;
    bool topmost = false;
    RECT monRect = {0,0,1920,1080};
    bool monHdrActive = false;      // 当前目标显示器在 Windows 中已开启 HDR
    bool swapHdr10 = false;         // 当前 swapchain 是否为 R10G10B10A2 + PQ/BT.2020

    // decoder
    ComPtr<IMFTransform> dec;
    ComPtr<ICodecAPI> codecApi;
    MFT_OUTPUT_STREAM_INFO outInfo = {};
    int decW = 0, decH = 0, decStride = 0, decFps = 120;
    bool decConfigured = false;
    int cfgCodec = 0;               // DCC1 byte10: 0=H.264, 1=HEVC Main10
    bool cfgHdr = false;            // DCC1 byte11 bit0: HDR10/PQ
    bool decIsP010 = false;         // 当前解码输出为 P010 10-bit
    bool streamHdr = false;         // 当前码流带 HDR10/PQ 元数据
    bool outputHdr10 = false;       // 当前实际按 HDR10 swapchain 输出（否则 SDR 色调映射）

    // 硬件解码（D3D11 零拷贝：解码器把 NV12/P010 纹理交给 GPU，GPU 内拷贝到可采样纹理后直接上屏）
    ComPtr<IMFDXGIDeviceManager> dxgiMgr;
    UINT dxgiResetToken = 0;
    bool hwDecode = false;          // 本次解码器会话实际走的是硬件纹理路径
    ComPtr<ID3D11Texture2D> hwCopyTex;
    ComPtr<ID3D11ShaderResourceView> hwSrvY, hwSrvUV;
    UINT hwCopyW = 0, hwCopyH = 0;

    // net
    SOCKET listenSock = INVALID_SOCKET;
    SOCKET clientSock = INVALID_SOCKET;
    uint32_t clientIp = 0;
    std::vector<uint8_t> rx;
    size_t rxOff = 0;
    bool gotConfig = false;
    int cfgW = 0, cfgH = 0, cfgFps = 0;

    // UDP 视频传输
    SOCKET udpSock = INVALID_SOCKET;
    sockaddr_in senderAddr = {};
    bool hasSenderAddr = false;
    bool udpMode = false;          // 本次连接已收到过 UDP 视频帧
    bool udpHasSeq = false;
    bool udpWaitKey = false;       // 丢帧后等下一个关键帧
    uint32_t udpNextSeq = 0;
    uint64_t udpGapSince = 0, udpLastKeyReq = 0;
    UdpSlot udpSlots[kUdpSlots];
    uint64_t udpFrames = 0, udpDrops = 0, udpNacks = 0, udpRetx = 0, udpKeyReqs = 0, udpDup = 0, udpFirstNZ = 0;

    // stats
    uint64_t statFrames = 0, statBytes = 0, lastFrames = 0, lastBytes = 0;
    uint64_t startTick = 0, lastStatTick = 0;
    uint64_t seqLast = 0, seqGap = 0;
    uint32_t lastSeq = 0; bool hasSeq = false;
    int pendingInputs = 0;
    LONGLONG feedQpc = 0;
    double decLatSumMs = 0; int decLatN = 0;
    double decLatAvgMs = 0;
};

static App g;
static bool DetectMonitorHdr();
static volatile bool gQuit = false;
static int gPort = 47777;
static int gMonitor = 0;
static int gDiscoverPort = 47779;          // 局域网自动发现 UDP 端口（与视频端口独立）
static int gHdrEnabled = 0;                // --hdr: 收到 HDR 流时按 HDR10 上屏（需显示器已开启 Windows HDR；否则自动 SDR 色调映射）
static std::string gFriendlyName;          // --name 自定义设备显示名（UTF-8），为空则用主机名
static std::string gGpuName = "Unknown GPU";
static int gMonCount = 1;
static int gMonRefresh = 60;
static std::wstring gMonDevice;
static std::atomic<bool> gStreaming{ false };

// ---------------------------------------------------------------- input injection
static void InjectInput(uint8_t type, uint16_t a, uint16_t b, const uint8_t* payload, uint32_t len) {
    if (g.noInput) return;
    const RECT& mr = g.monRect;
    auto sendMouse = [](DWORD flags, DWORD data) {
        INPUT in = {};
        in.type = INPUT_MOUSE; in.mi.dwFlags = flags; in.mi.mouseData = data;
        SendInput(1, &in, sizeof(in));
    };
    // 把虚拟桌面归一化坐标 (0..65535) 一次换算到绝对鼠标坐标（避免二次舍入累积误差）
    auto sendMouseAbsNorm = [&](double nx, double ny) {
        if (nx < 0) nx = 0; if (nx > 65535.0) nx = 65535.0;
        if (ny < 0) ny = 0; if (ny > 65535.0) ny = 65535.0;
        INPUT in = {};
        in.type = INPUT_MOUSE;
        in.mi.dx = (LONG)lround(nx); in.mi.dy = (LONG)lround(ny);
        in.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        SendInput(1, &in, sizeof(in));
    };
    auto sendKey = [](WORD vk, bool up) {
        INPUT in = {};
        in.type = INPUT_KEYBOARD; in.ki.wVk = vk; in.ki.wScan = 0; in.ki.dwFlags = up ? KEYEVENTF_KEYUP : 0;
        SendInput(1, &in, sizeof(in));
    };
    auto sendText = [](const uint8_t* data, uint32_t bytes) {
        uint32_t n = bytes / 2;
        std::vector<INPUT> ins; ins.reserve(n * 2);
        const uint16_t* w = (const uint16_t*)data;
        for (uint32_t i = 0; i < n; i++) {
            if (w[i] == 0) continue;
            INPUT d = {}; d.type = INPUT_KEYBOARD; d.ki.wVk = 0; d.ki.wScan = w[i]; d.ki.dwFlags = KEYEVENTF_UNICODE;
            INPUT u = d; u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
            ins.push_back(d); ins.push_back(u);
        }
        if (!ins.empty()) SendInput((UINT)ins.size(), ins.data(), sizeof(INPUT));
    };

    switch (type) {
        case 0: { // mouse move (absolute in 0..65535 inside receiver monitor) -> one-step normalize
            int vsL = GetSystemMetrics(SM_XVIRTUALSCREEN), vsT = GetSystemMetrics(SM_YVIRTUALSCREEN);
            int vsW = GetSystemMetrics(SM_CXVIRTUALSCREEN), vsH = GetSystemMetrics(SM_CYVIRTUALSCREEN);
            if (vsW < 2) vsW = 2; if (vsH < 2) vsH = 2;
            double fx = (double)(mr.left - vsL) + (double)a * (double)(mr.right - mr.left - 1) / 65535.0;
            double fy = (double)(mr.top - vsT) + (double)b * (double)(mr.bottom - mr.top - 1) / 65535.0;
            sendMouseAbsNorm(fx * 65535.0 / (double)(vsW - 1), fy * 65535.0 / (double)(vsH - 1));
            break;
        }
        case 1: sendMouse(MOUSEEVENTF_LEFTDOWN, 0); break;
        case 2: sendMouse(MOUSEEVENTF_LEFTUP, 0); break;
        case 3: sendMouse(MOUSEEVENTF_RIGHTDOWN, 0); break;
        case 4: sendMouse(MOUSEEVENTF_RIGHTUP, 0); break;
        case 5: sendMouse(MOUSEEVENTF_MIDDLEDOWN, 0); break;
        case 6: sendMouse(MOUSEEVENTF_MIDDLEUP, 0); break;
        case 7: { // wheel: a = vertical delta (int16), b = horizontal delta
            int16_t dy = (int16_t)a, dx = (int16_t)b;
            if (dy) sendMouse(MOUSEEVENTF_WHEEL, (DWORD)((int)dy * WHEEL_DELTA));
            if (dx) sendMouse(MOUSEEVENTF_HWHEEL, (DWORD)((int)dx * WHEEL_DELTA));
            break;
        }
        case 8: sendKey((WORD)a, b == 0); break;
        case 9: sendText(payload, len); break;
        default: break;
    }
    g.pendingInputs++;
}

// ---------------------------------------------------------------- D3D11
static const char* kShaderSrc = R"HLSL(
struct VSOut { float4 pos : SV_POSITION; float2 uv : TEXCOORD0; };
VSOut VSMain(uint id : SV_VertexID) {
    VSOut o;
    float2 uv = float2((id << 1) & 2, id & 2);
    o.uv = uv;
    o.pos = float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
    return o;
}
Texture2D<float>  texY  : register(t0);
Texture2D<float2> texUV : register(t1);
SamplerState      lin   : register(s0);
float4 PSMain(VSOut i) : SV_TARGET {
    float  y = texY.Sample(lin, i.uv);
    float2 c = texUV.Sample(lin, i.uv);
    // BT.709 limited range (TV range) -> RGB
    y = (y - 16.0 / 255.0) * (255.0 / 219.0);
    c = (c - 128.0 / 255.0) * (255.0 / 224.0);
    float r = y + 1.5748 * c.y;
    float g = y - 0.1873 * c.x - 0.4681 * c.y;
    float b = y + 1.8556 * c.x;
    return float4(saturate(float3(r, g, b)), 1.0);
}
)HLSL";

static const char* kHdrShaderSrc = R"HLSL(
struct VSOut { float4 pos : SV_POSITION; float2 uv : TEXCOORD0; };
Texture2D<float>  texY  : register(t0);
Texture2D<float2> texUV : register(t1);
SamplerState      lin   : register(s0);

// P010 limited range（10-bit 码值存于 16-bit 高 10 位）→ BT.2020 NCL 的 PQ 编码 R'G'B'
float3 DecodeHdrYcc(float2 uv) {
    float yv = texY.Sample(lin, uv) * 1023.984375;      // 65535 / 64 → 10-bit code
    float2 cv = texUV.Sample(lin, uv) * 1023.984375;
    float y = (yv - 64.0) / 876.0;
    float2 c = (cv - 512.0) / 896.0;
    return float3(y + 1.4746 * c.y, y - 0.1646 * c.x - 0.5713 * c.y, y + 1.8814 * c.x);
}

// HDR10 直出：swapchain 为 R10G10B10A2 + DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020，直接写 PQ BT.2020 RGB
float4 PSHdrPq(VSOut i) : SV_TARGET {
    return float4(saturate(DecodeHdrYcc(i.uv)), 1.0);
}

float3 PqToNits(float3 p) {
    float3 x = pow(max(p, 0.0), 1.0 / 78.84375);
    float3 num = max(x - 0.8359375, 0.0);
    float3 den = max(18.8515625 - 18.6875 * x, 1e-5);
    float3 y = pow(num / den, 1.0 / 0.1593017578125);
    return y * 10000.0;
}

// HDR 流 → SDR 显示：inverse PQ → 线性 nits（BT.2020）→ 203nits 参考白 + 亮部柔和压缩 → BT.709 → sRGB
float4 PSHdrToSdr(VSOut i) : SV_TARGET {
    float3 pq = saturate(DecodeHdrYcc(i.uv));
    float3 lin2020 = max(PqToNits(pq), 0.0);
    float3 x = lin2020 / 203.0;
    float3 mapped = x <= 1.0 ? x : 1.0 + 0.15 * tanh((x - 1.0) / 1.5);
    mapped = saturate(mapped);
    float3 lin709 = float3(
         1.6605 * mapped.r - 0.5876 * mapped.g - 0.0728 * mapped.b,
        -0.1246 * mapped.r + 1.1329 * mapped.g - 0.0083 * mapped.b,
        -0.0182 * mapped.r - 0.1006 * mapped.g + 1.1187 * mapped.b);
    lin709 = max(lin709, 0.0);
    float3 srgb = lin709 <= 0.0031308 ? lin709 * 12.92 : 1.055 * pow(max(lin709, 1e-6), 1.0 / 2.4) - 0.055;
    return float4(saturate(srgb), 1.0);
}
)HLSL";

// 创建（或按需重建）swapchain：HDR10 用 R10G10B10A2 + PQ/BT.2020 色彩空间；失败自动回退 SDR BGRA8。
static bool CreateSwapChainForD3D(bool wantHdr10) {
    if (!g.dev || !g.hwnd) return false;
    g.rtv.Reset(); g.swap.Reset();
    ComPtr<IDXGIDevice> dxgiDev; g.dev.As(&dxgiDev);
    ComPtr<IDXGIAdapter> adapter; dxgiDev->GetAdapter(&adapter);
    ComPtr<IDXGIFactory2> factory; adapter->GetParent(IID_PPV_ARGS(&factory));
    RECT rc; GetClientRect(g.hwnd, &rc);
    UINT w = (UINT)(rc.right - rc.left), h = (UINT)(rc.bottom - rc.top);
    if (w < 1) w = 1; if (h < 1) h = 1;

    auto tryCreate = [&](DXGI_FORMAT fmt, bool hdr) -> HRESULT {
        DXGI_SWAP_CHAIN_DESC1 sd = {};
        sd.Width = w; sd.Height = h;
        sd.Format = fmt;
        sd.SampleDesc.Count = 1;
        sd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        sd.BufferCount = 2;
        sd.Scaling = DXGI_SCALING_STRETCH;
        sd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        sd.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
        sd.Flags = g.tearing ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0;
        HRESULT hr = factory->CreateSwapChainForHwnd(g.dev.Get(), g.hwnd, &sd, nullptr, nullptr, &g.swap);
        if (FAILED(hr)) return hr;
        if (hdr) {
            ComPtr<IDXGISwapChain3> sc3;
            if (FAILED(g.swap.As(&sc3))) { g.swap.Reset(); return E_NOINTERFACE; }
            hr = sc3->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020);
            if (FAILED(hr)) { g.swap.Reset(); return hr; }
        }
        return S_OK;
    };

    g.swapHdr10 = false;
    if (wantHdr10) {
        HRESULT hr = tryCreate(DXGI_FORMAT_R10G10B10A2_UNORM, true);
        if (SUCCEEDED(hr)) g.swapHdr10 = true;
        else Log("HDR10 swapchain unavailable hr=0x%08X -> SDR tone mapping", (unsigned)hr);
    }
    if (!g.swap) {
        HRESULT hr = tryCreate(DXGI_FORMAT_B8G8R8A8_UNORM, false);
        if (FAILED(hr)) { Log("CreateSwapChainForHwnd failed hr=0x%08X", (unsigned)hr); return false; }
    }
    factory->MakeWindowAssociation(g.hwnd, DXGI_MWA_NO_ALT_ENTER);
    ComPtr<ID3D11Texture2D> back;
    g.swap->GetBuffer(0, IID_PPV_ARGS(&back));
    g.dev->CreateRenderTargetView(back.Get(), nullptr, &g.rtv);
    g.winW = w; g.winH = h;
    return true;
}

static bool InitD3D() {
    D3D_FEATURE_LEVEL fl[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };
    D3D_FEATURE_LEVEL got = D3D_FEATURE_LEVEL_11_0;
    // 自动适配：优先硬件+视频支持；老显卡/驱动不支持视频加速时退回普通硬件设备；再不行退回 WARP 软件渲染
    HRESULT hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                                   D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                                   fl, 2, D3D11_SDK_VERSION,
                                   &g.dev, &got, &g.ctx);
    bool hasVideoSupport = SUCCEEDED(hr);
    if (FAILED(hr)) {
        Log("D3D11 hardware+video device failed hr=0x%08X, retrying plain hardware device", (unsigned)hr);
        hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                               D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                               fl, 2, D3D11_SDK_VERSION, &g.dev, &got, &g.ctx);
    }
    if (FAILED(hr)) {
        Log("D3D11 hardware device failed hr=0x%08X, falling back to WARP software rasterizer", (unsigned)hr);
        hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_WARP, nullptr,
                               D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                               fl, 2, D3D11_SDK_VERSION, &g.dev, &got, &g.ctx);
    }
    if (FAILED(hr)) { Log("D3D11CreateDevice failed hr=0x%08X", (unsigned)hr); return false; }

    // 给 Media Foundation 建立 DXGI 设备管理器（硬件 H.264 解码零拷贝的前提）。
    // 失败不影响使用：解码器自动回退软件解码 + CPU 上传的旧路径。
    if (hasVideoSupport && SUCCEEDED(MFCreateDXGIDeviceManager(&g.dxgiResetToken, &g.dxgiMgr))) {
        ComPtr<ID3D10Multithread> mt;
        if (SUCCEEDED(g.dev.As(&mt))) mt->SetMultithreadProtected(TRUE);
        hr = g.dxgiMgr->ResetDevice(g.dev.Get(), g.dxgiResetToken);
        if (FAILED(hr)) { Log("DXGI device manager ResetDevice failed hr=0x%08X", (unsigned)hr); g.dxgiMgr.Reset(); }
    } else {
        g.dxgiMgr.Reset();
    }
    Log("DXGI device manager: %s (videoSupport=%d)", g.dxgiMgr ? "ok" : "unavailable", (int)hasVideoSupport);

    ComPtr<IDXGIDevice> dxgiDev;
    g.dev.As(&dxgiDev);
    ComPtr<IDXGIAdapter> adapter;
    dxgiDev->GetAdapter(&adapter);
    DXGI_ADAPTER_DESC ad; adapter->GetDesc(&ad);
    gGpuName = WideToUtf8(ad.Description);
    Log("D3D11 adapter: %ls  (fl=0x%X, vram=%llu MB)", ad.Description, (unsigned)got, (unsigned long long)(ad.DedicatedVideoMemory / (1024 * 1024)));

    ComPtr<IDXGIFactory2> factory;
    adapter->GetParent(IID_PPV_ARGS(&factory));

    // tearing support?
    ComPtr<IDXGIFactory5> f5;
    BOOL allowTearing = FALSE;
    if (SUCCEEDED(factory.As(&f5)))
        f5->CheckFeatureSupport(DXGI_FEATURE_PRESENT_ALLOW_TEARING, &allowTearing, sizeof(allowTearing));
    g.tearing = allowTearing != FALSE;
    Log("tearing support = %d", (int)g.tearing);

    if (!CreateSwapChainForD3D(false)) return false;

    // shaders
    ComPtr<ID3DBlob> vsb, psb, err;
    hr = D3DCompile(kShaderSrc, strlen(kShaderSrc), "duocast", nullptr, nullptr, "VSMain", "vs_5_0", 0, 0, &vsb, &err);
    if (FAILED(hr)) { Log("VS compile failed: %s", err ? (const char*)err->GetBufferPointer() : "?"); return false; }
    hr = D3DCompile(kShaderSrc, strlen(kShaderSrc), "duocast", nullptr, nullptr, "PSMain", "ps_5_0", 0, 0, &psb, &err);
    if (FAILED(hr)) { Log("PS compile failed: %s", err ? (const char*)err->GetBufferPointer() : "?"); return false; }
    g.dev->CreateVertexShader(vsb->GetBufferPointer(), vsb->GetBufferSize(), nullptr, &g.vs);
    g.dev->CreatePixelShader(psb->GetBufferPointer(), psb->GetBufferSize(), nullptr, &g.ps);
    hr = D3DCompile(kHdrShaderSrc, strlen(kHdrShaderSrc), "duocast_hdr", nullptr, nullptr, "PSHdrPq", "ps_5_0", 0, 0, &psb, &err);
    if (FAILED(hr)) { Log("PSHdrPq compile failed: %s", err ? (const char*)err->GetBufferPointer() : "?"); return false; }
    g.dev->CreatePixelShader(psb->GetBufferPointer(), psb->GetBufferSize(), nullptr, &g.psHdrPq);
    hr = D3DCompile(kHdrShaderSrc, strlen(kHdrShaderSrc), "duocast_hdr", nullptr, nullptr, "PSHdrToSdr", "ps_5_0", 0, 0, &psb, &err);
    if (FAILED(hr)) { Log("PSHdrToSdr compile failed: %s", err ? (const char*)err->GetBufferPointer() : "?"); return false; }
    g.dev->CreatePixelShader(psb->GetBufferPointer(), psb->GetBufferSize(), nullptr, &g.psHdrToSdr);

    D3D11_SAMPLER_DESC sdesc = {};
    sdesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    sdesc.AddressU = sdesc.AddressV = sdesc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    g.dev->CreateSamplerState(&sdesc, &g.sampler);
    return true;
}

static bool CreatePlaneTextures(int w, int h) {
    if (g.texW == (UINT)w && g.texH == (UINT)h && g.texY) return true;
    g.srvY.Reset(); g.srvUV.Reset(); g.texY.Reset(); g.texUV.Reset();
    D3D11_TEXTURE2D_DESC d = {};
    d.Width = (UINT)w; d.Height = (UINT)h; d.MipLevels = 1; d.ArraySize = 1;
    d.Format = DXGI_FORMAT_R8_UNORM; d.SampleDesc.Count = 1;
    d.Usage = D3D11_USAGE_DYNAMIC; d.BindFlags = D3D11_BIND_SHADER_RESOURCE; d.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    if (FAILED(g.dev->CreateTexture2D(&d, nullptr, &g.texY))) return false;
    d.Width = (UINT)(w / 2); d.Height = (UINT)(h / 2); d.Format = DXGI_FORMAT_R8G8_UNORM;
    if (FAILED(g.dev->CreateTexture2D(&d, nullptr, &g.texUV))) return false;
    D3D11_SHADER_RESOURCE_VIEW_DESC sv = {};
    sv.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D; sv.Texture2D.MipLevels = 1;
    sv.Format = DXGI_FORMAT_R8_UNORM;     g.dev->CreateShaderResourceView(g.texY.Get(), &sv, &g.srvY);
    sv.Format = DXGI_FORMAT_R8G8_UNORM;   g.dev->CreateShaderResourceView(g.texUV.Get(), &sv, &g.srvUV);
    g.texW = (UINT)w; g.texH = (UINT)h;
    Log("created NV12 plane textures %dx%d", w, h);
    return true;
}

static bool UploadNV12(const BYTE* src, int w, int h, int stride) {
    if (stride <= 0) stride = w;
    if (!g.texY || g.texW != (UINT)w || g.texH != (UINT)h) { if (!CreatePlaneTextures(w, h)) return false; }
    D3D11_MAPPED_SUBRESOURCE m;
    if (FAILED(g.ctx->Map(g.texY.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) return false;
    for (int y = 0; y < h; y++)
        memcpy((BYTE*)m.pData + (size_t)y * m.RowPitch, src + (size_t)y * stride, (size_t)w);
    g.ctx->Unmap(g.texY.Get(), 0);

    const BYTE* uv = src + (size_t)stride * h;
    if (FAILED(g.ctx->Map(g.texUV.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) return false;
    for (int y = 0; y < h / 2; y++)
        memcpy((BYTE*)m.pData + (size_t)y * m.RowPitch, uv + (size_t)y * stride, (size_t)w);
    g.ctx->Unmap(g.texUV.Get(), 0);
    return true;
}

static void Present(ID3D11ShaderResourceView* srvY, ID3D11ShaderResourceView* srvUV) {
    if (!g.rtv || !g.swap || !srvY || !srvUV) return;
    D3D11_VIEWPORT vp = { 0.f, 0.f, (float)g.winW, (float)g.winH, 0.f, 1.f };
    g.ctx->RSSetViewports(1, &vp);
    ID3D11RenderTargetView* rtvs[1] = { g.rtv.Get() };
    g.ctx->OMSetRenderTargets(1, rtvs, nullptr);
    // 全屏三角形完全覆盖整个渲染目标，无需 ClearRenderTargetView（每帧省一次全屏写）
    g.ctx->IASetInputLayout(nullptr);
    g.ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    g.ctx->VSSetShader(g.vs.Get(), nullptr, 0);
    ID3D11PixelShader* ps = g.ps.Get();
    if (g.decIsP010 && g.streamHdr) ps = g.swapHdr10 ? g.psHdrPq.Get() : g.psHdrToSdr.Get();
    g.ctx->PSSetShader(ps, nullptr, 0);
    ID3D11ShaderResourceView* srvs[2] = { srvY, srvUV };
    g.ctx->PSSetShaderResources(0, 2, srvs);
    ID3D11SamplerState* smps[1] = { g.sampler.Get() };
    g.ctx->PSSetSamplers(0, 1, smps);
    g.ctx->Draw(3, 0);
    ID3D11ShaderResourceView* nulls[2] = { nullptr, nullptr };
    g.ctx->PSSetShaderResources(0, 2, nulls);
    UINT flags = g.tearing ? DXGI_PRESENT_ALLOW_TEARING : 0;
    HRESULT hr = g.swap->Present(0, flags);
    if (FAILED(hr)) Log("Present failed hr=0x%08X", (unsigned)hr);
}

static bool ResizeSwapchain(UINT w, UINT h) {
    if (!g.swap) return false;
    if (w < 1) w = 1; if (h < 1) h = 1;
    g.rtv.Reset();
    HRESULT hr = g.swap->ResizeBuffers(0, w, h, DXGI_FORMAT_UNKNOWN, g.tearing ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0);
    if (FAILED(hr)) { Log("ResizeBuffers failed hr=0x%08X", (unsigned)hr); return false; }
    if (g.swapHdr10) {
        ComPtr<IDXGISwapChain3> sc3;
        if (SUCCEEDED(g.swap.As(&sc3))) sc3->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020);
    }
    ComPtr<ID3D11Texture2D> back;
    g.swap->GetBuffer(0, IID_PPV_ARGS(&back));
    g.dev->CreateRenderTargetView(back.Get(), nullptr, &g.rtv);
    g.winW = w; g.winH = h;
    return true;
}

// ---------------------------------------------------------------- Media Foundation decoder
static void DestroyDecoder() {
    if (g.dec) {
        g.dec->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
        g.dec->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
    }
    g.codecApi.Reset();
    g.dec.Reset();
    g.hwCopyTex.Reset(); g.hwSrvY.Reset(); g.hwSrvUV.Reset();
    g.hwCopyW = g.hwCopyH = 0;
    g.hwDecode = false;
    g.decConfigured = false;
    g.decW = g.decH = g.decStride = 0;
    g.decIsP010 = false;
    g.streamHdr = false;
}

static bool ConfigureOutputType(IMFMediaType* type) {
    if (!type) return false;
    UINT32 ow = 0, oh = 0;
    MFGetAttributeSize(type, MF_MT_FRAME_SIZE, &ow, &oh);
    UINT32 stride = 0;
    if (FAILED(type->GetUINT32(MF_MT_DEFAULT_STRIDE, &stride)) || (INT32)stride <= 0) stride = ow * (g.decIsP010 ? 2u : 1u);
    if (ow == 0 || oh == 0) return false;
    g.decW = (int)ow; g.decH = (int)oh;
    // decStride 统一按“字节/行”保存：NV12 为 w，P010 为 2w
    int minStride = (int)ow * (g.decIsP010 ? 2 : 1);
    g.decStride = (int)stride;
    if (g.decStride < minStride) g.decStride = minStride;
    Log("decoder output type set: %ux%u stride=%u format=%s", ow, oh, (unsigned)g.decStride, g.decIsP010 ? "P010" : "NV12");
    return true;
}

static bool NegotiateOutputType() {
    GUID want = g.decIsP010 ? MFVideoFormat_P010 : MFVideoFormat_NV12;
    // 优先让解码器给出它自己的 NV12 / P010 输出类型
    for (DWORD i = 0; i < 24; i++) {
        ComPtr<IMFMediaType> t;
        if (FAILED(g.dec->GetOutputAvailableType(0, i, &t))) break;
        GUID sub; t->GetGUID(MF_MT_SUBTYPE, &sub);
        if (sub == want) {
            if (SUCCEEDED(g.dec->SetOutputType(0, t.Get(), 0))) return ConfigureOutputType(t.Get());
        }
    }
    ComPtr<IMFMediaType> t;
    if (FAILED(MFCreateMediaType(&t))) return false;
    t->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    t->SetGUID(MF_MT_SUBTYPE, want);
    MFSetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, g.cfgW, g.cfgH);
    MFSetAttributeRatio(t.Get(), MF_MT_FRAME_RATE, g.cfgFps, 1);
    MFSetAttributeRatio(t.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    if (FAILED(g.dec->SetOutputType(0, t.Get(), 0))) { Log("SetOutputType(%s) failed", g.decIsP010 ? "P010" : "NV12"); return false; }
    return ConfigureOutputType(t.Get());
}

// 供 InitHevcDecoder 使用的候选配置尝试（每次用全新 MFT 实例，可分别尝试带/不带 D3D11 设备管理器）
static bool TryInitHevcCandidate(IMFActivate* act, const wchar_t* name, int w, int h, int fps, bool useHwMgr) {
    ComPtr<IMFTransform> cand;
    if (FAILED(act->ActivateObject(IID_PPV_ARGS(&cand))) || !cand) return false;
    ComPtr<IMFAttributes> attrs;
    cand->GetAttributes(&attrs);
    if (attrs) {
        UINT32 isAsync = 0; attrs->GetUINT32(MF_TRANSFORM_ASYNC, &isAsync);
        if (isAsync) attrs->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE);
        attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
    }
    bool hwManagerSet = false;
    if (useHwMgr && attrs && g.dxgiMgr) {
        UINT32 d3dAware = 0;
        if (SUCCEEDED(attrs->GetUINT32(MF_SA_D3D11_AWARE, &d3dAware)) && d3dAware) {
            if (SUCCEEDED(cand->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, (ULONG_PTR)g.dxgiMgr.Get()))) hwManagerSet = true;
        }
    }
    ComPtr<ICodecAPI> cap;
    if (SUCCEEDED(cand->QueryInterface(IID_PPV_ARGS(&cap)))) {
        VARIANT v; VariantInit(&v); v.vt = VT_BOOL; v.boolVal = VARIANT_TRUE;
        cap->SetValue(&CODECAPI_AVLowLatencyMode, &v);
        cap->SetValue(&CODECAPI_AVDecDisableVideoPostProcessing, &v);
        }
    ComPtr<IMFMediaType> in;
    MFCreateMediaType(&in);
    in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    in->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_HEVC);
    MFSetAttributeSize(in.Get(), MF_MT_FRAME_SIZE, w, h);
    MFSetAttributeRatio(in.Get(), MF_MT_FRAME_RATE, fps, 1);
    MFSetAttributeRatio(in.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    HRESULT hr = cand->SetInputType(0, in.Get(), 0);
    if (FAILED(hr)) return false;

    g.dec = cand;
    g.decIsP010 = true;
    if (!NegotiateOutputType()) { g.dec.Reset(); return false; }

    cand->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    cand->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    cand->GetOutputStreamInfo(0, &g.outInfo);
    g.hwDecode = hwManagerSet && (g.outInfo.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0;
    g.codecApi = cap;
    Log("HEVC decoder selected: %ls  d3dMgr=%d outFlags=0x%X cbSize=%u path=%s",
        name ? name : L"?", (int)hwManagerSet, g.outInfo.dwFlags, g.outInfo.cbSize, g.hwDecode ? "D3D11-HW" : "SW-P010");
    return true;
}

static bool InitHevcDecoder(int w, int h, int fps) {
    IMFActivate** acts = nullptr; UINT32 count = 0;
    MFTEnumEx(MFT_CATEGORY_VIDEO_DECODER, MFT_ENUM_FLAG_ALL | MFT_ENUM_FLAG_SORTANDFILTER, nullptr, nullptr, &acts, &count);
    Log("enumerated %u decoder MFT(s) for HEVC Main10", count);
    bool ok = false;
    for (UINT32 i = 0; i < count && !ok; i++) {
        WCHAR* name = nullptr; UINT32 cch = 0;
        acts[i]->GetAllocatedString(MFT_FRIENDLY_NAME_Attribute, &name, &cch);
        // 先看该 MFT 是否列出 HEVC 输入类型（没有列出任何输入类型的也尝试直连）
        bool listsAny = false, listsHevc = false;
        {
            ComPtr<IMFTransform> probe;
            if (SUCCEEDED(acts[i]->ActivateObject(IID_PPV_ARGS(&probe))) && probe) {
                for (DWORD k = 0; k < 16; k++) {
                    ComPtr<IMFMediaType> t;
                    if (FAILED(probe->GetInputAvailableType(0, k, &t))) break;
                    listsAny = true;
                    GUID sub; t->GetGUID(MF_MT_SUBTYPE, &sub);
                    if (sub == MFVideoFormat_HEVC) { listsHevc = true; break; }
                }
            }
        }
        if (listsAny && !listsHevc) { if (name) CoTaskMemFree(name); continue; }
        // 优先硬件 D3D11 设备管理器路径（零拷贝）；失败再试纯 CPU 输出路径
        if (TryInitHevcCandidate(acts[i], name, w, h, fps, true)) {
            ok = true;
        } else if (TryInitHevcCandidate(acts[i], name, w, h, fps, false)) {
            ok = true;
        }
        if (name) CoTaskMemFree(name);
    }
    if (acts) { for (UINT32 i = 0; i < count; i++) acts[i]->Release(); CoTaskMemFree(acts); }
    if (!ok) { Log("no usable HEVC Main10 decoder MFT found (install HEVC Video Extensions?)"); return false; }
    Log("decoder ready: %dx%d@%d lowLatency=1 HEVC Main10 outFlags=0x%X cbSize=%u path=%s",
        w, h, g.cfgFps, g.outInfo.dwFlags, g.outInfo.cbSize, g.hwDecode ? "D3D11-HW-P010" : "SW-P010");
    g.decConfigured = true;
    return true;
}

static bool InitDecoder(int w, int h, int fps, const uint8_t* avcC, uint32_t avcCLen, int codec = 0, bool hdr = false) {
    DestroyDecoder();
    g.cfgW = w; g.cfgH = h; g.cfgFps = fps > 0 ? fps : 120;
    g.cfgCodec = codec;
    g.cfgHdr = hdr;
    g.decIsP010 = (codec == 1);
    g.streamHdr = (codec == 1 && hdr);
    if (codec == 1) return InitHevcDecoder(w, h, g.cfgFps);
    if (codec != 0) { Log("unsupported codec id=%d", codec); return false; }

    HRESULT hr = CoCreateInstance(CLSID_CMSH264DecoderMFT, nullptr, CLSCTX_INPROC_SERVER,
                                  IID_PPV_ARGS(&g.dec));
    if (FAILED(hr)) { Log("CoCreateInstance(CMSH264DecoderMFT) failed hr=0x%08X", (unsigned)hr); return false; }

    ComPtr<IMFAttributes> attrs;
    g.dec->GetAttributes(&attrs);
    if (attrs) attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
    UINT32 d3dAware = 0;
    bool hwManagerSet = false;
    if (attrs && SUCCEEDED(attrs->GetUINT32(MF_SA_D3D11_AWARE, &d3dAware)) && d3dAware && g.dxgiMgr) {
        hr = g.dec->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, (ULONG_PTR)g.dxgiMgr.Get());
        if (SUCCEEDED(hr)) hwManagerSet = true;
        Log("decoder D3D11 aware=%u, SET_D3D_MANAGER hr=0x%08X", (unsigned)d3dAware, (unsigned)hr);
    } else {
        Log("decoder not D3D11 aware (aware=%u) -> software decode", (unsigned)d3dAware);
    }
    if (SUCCEEDED(g.dec->QueryInterface(IID_PPV_ARGS(&g.codecApi)))) {
        VARIANT v; VariantInit(&v); v.vt = VT_BOOL; v.boolVal = VARIANT_TRUE;
        g.codecApi->SetValue(&CODECAPI_AVLowLatencyMode, &v);
        g.codecApi->SetValue(&CODECAPI_AVDecDisableVideoPostProcessing, &v);
        if (hwManagerSet) g.codecApi->SetValue(&CODECAPI_AVDecVideoAcceleration_H264, &v);
    }

    ComPtr<IMFMediaType> in;
    MFCreateMediaType(&in);
    in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    in->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
    MFSetAttributeSize(in.Get(), MF_MT_FRAME_SIZE, w, h);
    MFSetAttributeRatio(in.Get(), MF_MT_FRAME_RATE, g.cfgFps, 1);
    MFSetAttributeRatio(in.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    if (avcC && avcCLen > 0) in->SetBlob(MF_MT_MPEG_SEQUENCE_HEADER, avcC, avcCLen);
    hr = g.dec->SetInputType(0, in.Get(), 0);
    if (FAILED(hr)) { Log("SetInputType failed hr=0x%08X", (unsigned)hr); return false; }

    if (!NegotiateOutputType()) return false;

    g.dec->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    g.dec->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    g.dec->GetOutputStreamInfo(0, &g.outInfo);
    // 硬件 MFT 自己提供输出样本（样本缓冲是 D3D11 纹理）；否则按软件路径由我们分配内存缓冲
    g.hwDecode = hwManagerSet && (g.outInfo.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0;
    Log("decoder ready: %dx%d@%d lowLatency=1 outFlags=0x%X cbSize=%u path=%s",
        w, h, g.cfgFps, g.outInfo.dwFlags, g.outInfo.cbSize, g.hwDecode ? "D3D11-HW" : "SW");
    g.decConfigured = true;
    return true;
}

// 硬件路径：解码器输出的 NV12 纹理是 DECODER-only（bind=0x200，无法直接建 SRV），
// 在 GPU 内做一次 CopySubresourceRegion 到我们自己带 SHADER_RESOURCE 的 NV12 纹理，再建 Y/UV 两个 SRV。
// 全程零 CPU 读回、零上传。
static bool BindHwTexture(ID3D11Texture2D* tex, UINT sub, ID3D11ShaderResourceView** outY, ID3D11ShaderResourceView** outUV) {
    D3D11_TEXTURE2D_DESC td = {};
    tex->GetDesc(&td);
    DXGI_FORMAT copyFmt = g.decIsP010 ? DXGI_FORMAT_P010 : DXGI_FORMAT_NV12;
    bool needCreate = !g.hwCopyTex || g.hwCopyW != td.Width || g.hwCopyH != td.Height;
    if (!needCreate) {
        D3D11_TEXTURE2D_DESC cd = {}; g.hwCopyTex->GetDesc(&cd);
        if (cd.Format != copyFmt) needCreate = true;
    }
    if (needCreate) {
        g.hwSrvY.Reset(); g.hwSrvUV.Reset(); g.hwCopyTex.Reset();
        D3D11_TEXTURE2D_DESC d = {};
        d.Width = td.Width; d.Height = td.Height;
        d.MipLevels = 1; d.ArraySize = 1;
        d.Format = copyFmt;
        d.SampleDesc.Count = 1;
        d.Usage = D3D11_USAGE_DEFAULT;
        d.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        HRESULT hr = g.dev->CreateTexture2D(&d, nullptr, &g.hwCopyTex);
        if (SUCCEEDED(hr)) {
            D3D11_SHADER_RESOURCE_VIEW_DESC sv = {};
            sv.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
            sv.Texture2D.MostDetailedMip = 0;
            sv.Texture2D.MipLevels = 1;
            sv.Format = g.decIsP010 ? DXGI_FORMAT_R16_UNORM : DXGI_FORMAT_R8_UNORM;
            hr = g.dev->CreateShaderResourceView(g.hwCopyTex.Get(), &sv, &g.hwSrvY);
            if (SUCCEEDED(hr)) {
                sv.Format = g.decIsP010 ? DXGI_FORMAT_R16G16_UNORM : DXGI_FORMAT_R8G8_UNORM;
                hr = g.dev->CreateShaderResourceView(g.hwCopyTex.Get(), &sv, &g.hwSrvUV);
            }
        }
        if (FAILED(hr)) {
            static int logged = 0;
            if (logged++ < 3) Log("CreateHwTarget failed hr=0x%08X %ux%u fmt=%d", (unsigned)hr, td.Width, td.Height, (int)copyFmt);
            return false;
        }
        g.hwCopyW = td.Width; g.hwCopyH = td.Height;
    }
    g.ctx->CopySubresourceRegion(g.hwCopyTex.Get(), 0, 0, 0, 0, tex, sub, nullptr);
    *outY = g.hwSrvY.Get(); *outUV = g.hwSrvUV.Get();
    return true;
}

// HDR CPU 上传路径：把 P010 拆到 R16_UNORM(Y) 与 R16G16_UNORM(UV) 两张动态纹理
static bool CreateP010Textures(int w, int h) {
    if (g.texP010W == (UINT)w && g.texP010H == (UINT)h && g.texP010Y && g.texP010UV) return true;
    g.srvP010Y.Reset(); g.srvP010UV.Reset(); g.texP010Y.Reset(); g.texP010UV.Reset();
    D3D11_TEXTURE2D_DESC d = {};
    d.Width = (UINT)w; d.Height = (UINT)h; d.MipLevels = 1; d.ArraySize = 1;
    d.Format = DXGI_FORMAT_R16_UNORM; d.SampleDesc.Count = 1;
    d.Usage = D3D11_USAGE_DYNAMIC; d.BindFlags = D3D11_BIND_SHADER_RESOURCE; d.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    if (FAILED(g.dev->CreateTexture2D(&d, nullptr, &g.texP010Y))) return false;
    d.Width = (UINT)(w / 2); d.Height = (UINT)(h / 2); d.Format = DXGI_FORMAT_R16G16_UNORM;
    if (FAILED(g.dev->CreateTexture2D(&d, nullptr, &g.texP010UV))) return false;
    D3D11_SHADER_RESOURCE_VIEW_DESC sv = {};
    sv.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D; sv.Texture2D.MipLevels = 1;
    sv.Format = DXGI_FORMAT_R16_UNORM;    g.dev->CreateShaderResourceView(g.texP010Y.Get(), &sv, &g.srvP010Y);
    sv.Format = DXGI_FORMAT_R16G16_UNORM; g.dev->CreateShaderResourceView(g.texP010UV.Get(), &sv, &g.srvP010UV);
    g.texP010W = (UINT)w; g.texP010H = (UINT)h;
    Log("created P010 upload textures %dx%d", w, h);
    return true;
}

static bool UploadP010(const BYTE* src, int w, int h, int strideBytes) {
    if (strideBytes < w * 2) strideBytes = w * 2;
    if (!g.texP010Y || !g.texP010UV || g.texP010W != (UINT)w || g.texP010H != (UINT)h) { if (!CreateP010Textures(w, h)) return false; }
    D3D11_MAPPED_SUBRESOURCE m;
    if (FAILED(g.ctx->Map(g.texP010Y.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) return false;
    for (int y = 0; y < h; y++)
        memcpy((BYTE*)m.pData + (size_t)y * m.RowPitch, src + (size_t)y * strideBytes, (size_t)w * 2);
    g.ctx->Unmap(g.texP010Y.Get(), 0);

    const BYTE* uv = src + (size_t)strideBytes * h;
    if (FAILED(g.ctx->Map(g.texP010UV.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) return false;
    for (int y = 0; y < h / 2; y++)
        memcpy((BYTE*)m.pData + (size_t)y * m.RowPitch, uv + (size_t)y * strideBytes, (size_t)w * 2);
    g.ctx->Unmap(g.texP010UV.Get(), 0);
    return true;
}

static bool DecodeSampleToTexture(IMFSample* smp, ID3D11ShaderResourceView** outY, ID3D11ShaderResourceView** outUV) {
    if (g.hwDecode) {
        ComPtr<IMFMediaBuffer> mb;
        if (SUCCEEDED(smp->GetBufferByIndex(0, &mb))) {
            ComPtr<IMFDXGIBuffer> dxb;
            if (SUCCEEDED(mb.As(&dxb))) {
                ComPtr<ID3D11Texture2D> tex;
                UINT sub = 0;
                if (SUCCEEDED(dxb->GetResource(IID_PPV_ARGS(&tex))) && SUCCEEDED(dxb->GetSubresourceIndex(&sub))) {
                    if (BindHwTexture(tex.Get(), sub, outY, outUV)) return true;
                }
            }
        }
        // 少数驱动在个别帧上拿不到 DXGI 缓冲：继续尝试 CPU 读回路径（不换解码器，保证不断流）
    }
    ComPtr<IMFMediaBuffer> mb;
    if (FAILED(smp->ConvertToContiguousBuffer(&mb))) return false;
    BYTE* p = nullptr; DWORD len = 0;
    if (FAILED(mb->Lock(&p, nullptr, &len))) return false;
    int w = g.decW, h = g.decH, stride = g.decStride;
    // stride 为字节/行：NV12 = w → w*h*3/2；P010 = 2w → 2w*h*3/2 = 3wh
    size_t need = (size_t)stride * h * 3 / 2;
    bool ok = false;
    if (g.decIsP010) {
        if (len >= (DWORD)need) ok = UploadP010(p, w, h, stride);
        else Log("decoded P010 buffer too small: len=%u (need=%zu)", len, need);
        mb->Unlock();
        if (ok) { *outY = g.srvP010Y.Get(); *outUV = g.srvP010UV.Get(); }
        return ok;
    }
    if (stride < w) stride = w;
    need = (size_t)stride * h * 3 / 2;
    if (len >= (DWORD)need) {
        ok = UploadNV12(p, w, h, stride);
    } else if (len >= (DWORD)((size_t)w * h * 3 / 2)) {
        ok = UploadNV12(p, w, h, w);
    } else {
        Log("decoded buffer too small: len=%u (need=%zu)", len, need);
    }
    mb->Unlock();
    if (ok) { *outY = g.srvY.Get(); *outUV = g.srvUV.Get(); }
    return ok;
}

static void DrainOutput() {
    if (!g.dec) return;
    for (;;) {
        bool own = !(g.outInfo.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES);
        ComPtr<IMFSample> os;
        ComPtr<IMFMediaBuffer> obuf;
        MFT_OUTPUT_DATA_BUFFER ob = {};
        ob.dwStreamID = 0;
        if (own) {
            MFCreateSample(&os);
            DWORD defaultCb = (DWORD)((size_t)g.decW * g.decH * 3 / 2);
            if (g.decIsP010) defaultCb = (DWORD)((size_t)g.decW * g.decH * 3);
            DWORD cb = g.outInfo.cbSize ? g.outInfo.cbSize : defaultCb + 4096;
            MFCreateMemoryBuffer(cb, &obuf);
            os->AddBuffer(obuf.Get());
            ob.pSample = os.Get();
        }
        DWORD status = 0;
        HRESULT hr = g.dec->ProcessOutput(0, 1, &ob, &status);
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) break;
        if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
            Log("decoder stream change -> renegotiate output type");
            if (!NegotiateOutputType()) break;
            continue;
        }
        if (FAILED(hr)) { Log("ProcessOutput failed hr=0x%08X status=0x%X", (unsigned)hr, (unsigned)status); break; }

        IMFSample* outSmp = ob.pSample;
        if (outSmp) {
            ID3D11ShaderResourceView* srvY = nullptr;
            ID3D11ShaderResourceView* srvUV = nullptr;
            bool ok = DecodeSampleToTexture(outSmp, &srvY, &srvUV);
            if (g.feedQpc) {
                LARGE_INTEGER f, now; QueryPerformanceFrequency(&f); QueryPerformanceCounter(&now);
                g.decLatSumMs += (double)(now.QuadPart - g.feedQpc) * 1000.0 / (double)f.QuadPart;
                g.decLatN++;
                g.feedQpc = 0;
            }
            if (ok) Present(srvY, srvUV);   // 必须在 outSmp->Release() 之前：硬件纹理由样本持有
            g.statFrames++;
            outSmp->Release();
            if (own) os.Detach(); // 已手工 Release，避免 ComPtr 二次释放
        }
        if (ob.pEvents) ob.pEvents->Release();
    }
}

static bool FeedFrame(const uint8_t* data, uint32_t len, uint64_t ptsUs, bool key) {
    if (!g.decConfigured) return false;
    ComPtr<IMFMediaBuffer> buf;
    if (FAILED(MFCreateMemoryBuffer(len, &buf))) return false;
    BYTE* dst = nullptr;
    if (FAILED(buf->Lock(&dst, nullptr, nullptr))) return false;
    memcpy(dst, data, len);
    buf->Unlock();
    buf->SetCurrentLength(len);
    ComPtr<IMFSample> smp;
    MFCreateSample(&smp);
    smp->AddBuffer(buf.Get());
    smp->SetSampleTime((LONGLONG)(ptsUs * 10));
    smp->SetSampleDuration((LONGLONG)(10000000LL / (g.cfgFps > 0 ? g.cfgFps : 120)));

    HRESULT hr = E_FAIL;
    LARGE_INTEGER q; QueryPerformanceCounter(&q);
    g.feedQpc = q.QuadPart;
    for (int i = 0; i < 64; i++) {
        hr = g.dec->ProcessInput(0, smp.Get(), 0);
        if (hr != MF_E_NOTACCEPTING) break;
        DrainOutput();
        QueryPerformanceCounter(&q); g.feedQpc = q.QuadPart;
    }
    if (FAILED(hr) && hr != MF_E_NOTACCEPTING) {
        Log("ProcessInput failed hr=0x%08X (len=%u key=%d)", (unsigned)hr, len, (int)key);
        return false;
    }
    DrainOutput();
    g.feedQpc = 0;
    return true;
}

// ---------------------------------------------------------------- network
static bool StartListening() {
    g.listenSock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (g.listenSock == INVALID_SOCKET) { Log("socket() failed"); return false; }
    int opt = 1; setsockopt(g.listenSock, SOL_SOCKET, SO_REUSEADDR, (const char*)&opt, sizeof(opt));
    sockaddr_in sa = {};
    sa.sin_family = AF_INET; sa.sin_addr.s_addr = htonl(INADDR_ANY); sa.sin_port = htons((u_short)gPort);
    if (bind(g.listenSock, (sockaddr*)&sa, sizeof(sa)) == SOCKET_ERROR) {
        Log("bind(%d) failed err=%d", gPort, WSAGetLastError()); return false;
    }
    if (listen(g.listenSock, 4) == SOCKET_ERROR) { Log("listen failed"); return false; }
    u_long nb = 1; ioctlsocket(g.listenSock, FIONBIO, &nb);

    // 同时监听同端口的 UDP（新协议视频走 UDP，TCP 只走 CFG/键鼠控制）
    g.udpSock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (g.udpSock != INVALID_SOCKET) {
        int opt2 = 1; setsockopt(g.udpSock, SOL_SOCKET, SO_REUSEADDR, (const char*)&opt2, sizeof(opt2));
        int rbuf = 4 * 1024 * 1024; setsockopt(g.udpSock, SOL_SOCKET, SO_RCVBUF, (const char*)&rbuf, sizeof(rbuf));
        sockaddr_in ua = {};
        ua.sin_family = AF_INET; ua.sin_addr.s_addr = htonl(INADDR_ANY); ua.sin_port = htons((u_short)gPort);
        if (bind(g.udpSock, (sockaddr*)&ua, sizeof(ua)) == SOCKET_ERROR) {
            Log("UDP bind(%d) failed err=%d, fallback to TCP video", gPort, WSAGetLastError());
            closesocket(g.udpSock); g.udpSock = INVALID_SOCKET;
        } else {
            u_long nb2 = 1; ioctlsocket(g.udpSock, FIONBIO, &nb2);
            Log("UDP listening on port %d", gPort);
        }
    }
    Log("listening on port %d", gPort);
    return true;
}

static void ResetUdpState() {
    for (int i = 0; i < kUdpSlots; i++) {
        UdpSlot& s = g.udpSlots[i];
        s.used = false; s.complete = false;
        if (s.data.capacity() > 1024 * 1024) { std::vector<uint8_t>().swap(s.data); }
        s.data.clear(); s.bmp.clear();
    }
    g.udpMode = false; g.udpHasSeq = false; g.udpWaitKey = false; g.udpNextSeq = 0;
    g.udpGapSince = 0; g.udpLastKeyReq = 0;
    g.hasSenderAddr = false;
    g.udpFrames = g.udpDrops = g.udpNacks = g.udpRetx = g.udpKeyReqs = g.udpDup = g.udpFirstNZ = 0;
}

static void DisconnectClient(const char* why) {
    Log("client disconnected (%s), rx=%zu", why, g.rx.size());
    gStreaming = false;
    if (g.clientSock != INVALID_SOCKET) { closesocket(g.clientSock); g.clientSock = INVALID_SOCKET; }
    g.rx.clear(); g.rxOff = 0; g.gotConfig = false; g.hasSeq = false;
    g.clientIp = 0;
    ResetUdpState();
    DestroyDecoder();
    if (g.swapHdr10) CreateSwapChainForD3D(false);
    g.outputHdr10 = false; g.cfgCodec = 0; g.cfgHdr = false;
    SetWindowTextW(g.hwnd, L"DuoCast — 等待 Mac 连接…");
    // 窗口化模式断开后隐藏窗口，不留在桌面上遮挡其他应用；全屏模式保持等待画面
    if (!g.fullscreen && g.hwnd) ShowWindow(g.hwnd, SW_HIDE);
}

static void OnInput(uint8_t type, uint16_t a, uint16_t b, const uint8_t* payload, uint32_t len) {
    InjectInput(type, a, b, payload, len);
}

static void ParseMessages() {
    for (;;) {
        size_t avail = g.rx.size() - g.rxOff;
        if (avail < 4) return;
        const uint8_t* p = g.rx.data() + g.rxOff;
        if (!memcmp(p, "DCC1", 4)) {
            if (avail < 16) return;
            int w = rd16(p + 4), h = rd16(p + 6), fps = rd16(p + 8);
            int codec = p[10];
            int flags = p[11];
            uint32_t ln = rd32(p + 12);
            if (avail < 16 + (size_t)ln) return;
            bool hdrStream = (codec == 1) && ((flags & 1) != 0);
            Log("CFG %dx%d@%d codec=%s hdr=%d payload=%u", w, h, fps,
                codec == 1 ? "HEVC Main10" : (codec == 0 ? "H.264" : "unknown"), (int)hdrStream, ln);
            if (hdrStream) g.monHdrActive = DetectMonitorHdr();   // 每次新流开始时重查 Windows HDR 是否已开启（无需重启）
            bool wantHdr10 = false;
            if (codec == 0 || (codec == 1 && hdrStream)) {
                if (hdrStream && gHdrEnabled && g.monHdrActive) {
                    if (!g.swapHdr10) {
                        if (!CreateSwapChainForD3D(true)) { Log("swapchain rebuild failed, keep current"); }
                    }
                    wantHdr10 = g.swapHdr10;
                } else {
                    if (g.swapHdr10 || !g.swap) CreateSwapChainForD3D(false);
                    wantHdr10 = false;
                }
                g.outputHdr10 = wantHdr10;
                if (InitDecoder(w, h, fps, p + 16, ln, codec, hdrStream)) {
                    g.gotConfig = true; g.startTick = GetTickCount64(); g.lastStatTick = g.startTick;
                    if (codec == 1) {
                        if (wantHdr10) Log("HDR stream -> HDR10 output (R10G10B10A2, PQ/BT.2020)");
                        else Log("HDR stream -> SDR tone mapping (%s)", gHdrEnabled ? "显示器的 Windows HDR 未开启" : "HDR 开关未开启");
                    }
                } else {
                    Log("InitDecoder failed (codec=%d hdr=%d)", codec, (int)hdrStream);
                }
            } else if (codec == 1) {
                Log("HEVC stream without HDR flag unsupported, ignored");
            }
            g.rxOff += 16 + ln;
        } else if (!memcmp(p, "DCF1", 4)) {
            if (avail < 24) return;
            uint32_t seq = rd32(p + 4);
            uint64_t pts = rd64(p + 8);
            uint8_t flags = p[16];
            uint32_t ln = rd32(p + 20);
            if (avail < 24 + (size_t)ln) return;
            if (g.hasSeq && seq != g.lastSeq + 1) g.seqGap += (uint32_t)(seq - g.lastSeq - 1);
            g.lastSeq = seq; g.hasSeq = true;
            g.statBytes += ln + 24;
            if (g.gotConfig) FeedFrame(p + 24, ln, pts, (flags & 1) != 0);
            g.rxOff += 24 + ln;
        } else if (!memcmp(p, "DCI1", 4)) {
            if (avail < 16) return;
            uint8_t type = p[4];
            uint16_t a = rd16(p + 8), b = rd16(p + 10);
            uint32_t ln = rd32(p + 12);
            if (avail < 16 + (size_t)ln) return;
            OnInput(type, a, b, p + 16, ln);
            g.rxOff += 16 + ln;
        } else {
            Log("protocol desync: %02X %02X %02X %02X", p[0], p[1], p[2], p[3]);
            DisconnectClient("desync");
            return;
        }
        // 收缩缓冲
        if (g.rxOff > 0 && (g.rxOff == g.rx.size() || g.rxOff > 1024 * 1024)) {
            g.rx.erase(g.rx.begin(), g.rx.begin() + g.rxOff);
            g.rxOff = 0;
        }
    }
}

// ---------------------------------------------------------------- UDP video transport
static void UdpSendToSender(const uint8_t* pkt, int len) {
    if (g.udpSock == INVALID_SOCKET || !g.hasSenderAddr) return;
    sendto(g.udpSock, (const char*)pkt, len, 0, (const sockaddr*)&g.senderAddr, sizeof(g.senderAddr));
}

// 请求发送端立刻出一个关键帧（'DCK1'）
static void UdpRequestKey() {
    uint64_t now = GetTickCount64();
    if (now - g.udpLastKeyReq < 30) return;
    g.udpLastKeyReq = now;
    uint8_t pkt[8];
    memcpy(pkt, "DCK1", 4);
    uint32_t s = g.udpNextSeq; memcpy(pkt + 4, &s, 4);
    UdpSendToSender(pkt, 8);
    g.udpKeyReqs++;
}

// 针对某帧缺失的分片发 NACK（'DCN1'：magic | frameSeq(u32) | count(u16) | rsv(u16) | 缺失分片索引列表(u16[count])）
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
    g.udpNacks += (uint64_t)count;
    s.nackSent += (uint32_t)count;
}

// 整帧重传请求：这一帧一个分片都没到（常见于单分片小帧的包丢了），让发送端把整帧重发一遍（count=0xFFFF 约定）
static void UdpSendNackAll(uint32_t seq) {
    uint8_t pkt[12];
    memcpy(pkt, "DCN1", 4);
    memcpy(pkt + 4, &seq, 4);
    uint16_t c = 0xFFFF; memcpy(pkt + 8, &c, 2); pkt[10] = pkt[11] = 0;
    UdpSendToSender(pkt, 12);
    g.udpNacks++;
}

static void HandleUdpDatagram(const uint8_t* p, int n, const sockaddr_in& from) {
    if (n < 18 || memcmp(p, "DCV1", 4) != 0) return;
    if (!g.hasSenderAddr || g.senderAddr.sin_port != from.sin_port) {
        g.senderAddr = from; g.senderAddr.sin_family = AF_INET; g.hasSenderAddr = true;
    }
    uint8_t flags = p[4];
    uint16_t fragIdx = rd16(p + 6), fragCount = rd16(p + 8);
    uint32_t seq = rd32(p + 10), frameLen = rd32(p + 14);
    if (fragCount == 0 || fragCount > 8192 || fragIdx >= fragCount || frameLen > kUdpMaxFrame || frameLen < 24) return;
    // 已经解码消费过的旧帧（迟到/重传分片）直接忽略，否则会被当成新帧重新组装并触发无意义的 NACK
    if (g.udpHasSeq && (int32_t)(seq - g.udpNextSeq) < 0) return;

    uint64_t now = GetTickCount64();
    UdpSlot& s = g.udpSlots[seq % kUdpSlots];
    if (s.used && s.seq != seq) {
        if ((int32_t)(seq - s.seq) < 0) return;   // 迟到的旧帧分片，忽略
        if (!s.complete) g.udpDrops++;
        s.used = false;
    }
    if (!s.used) {
        s.used = true; s.complete = false; s.key = (flags & 1) != 0;
        s.seq = seq; s.frameLen = frameLen; s.fragCount = fragCount; s.got = 0;
        s.firstTick = now; s.lastNackTick = 0; s.nackSent = 0;
        if (s.data.size() != frameLen) s.data.resize(frameLen);
        size_t nb = (fragCount + 7) / 8;
        if (s.bmp.size() != nb) s.bmp.resize(nb);
        memset(s.bmp.data(), 0, nb);
        if (fragIdx != 0) g.udpFirstNZ++;
    }
    int payLen = n - 18;
    size_t off = (size_t)fragIdx * kUdpChunk;
    if (off >= frameLen) return;
    if (off + payLen > frameLen) payLen = (int)(frameLen - off);
    memcpy(s.data.data() + off, p + 18, payLen);
    if (flags & 2) g.udpRetx++;
    if (s.bit(fragIdx)) { g.udpDup++; }
    else { s.setBit(fragIdx); s.got++; }
    g.udpMode = true;
    if (s.got == s.fragCount) { s.complete = true; return; }
    // 发现缺口（fragIdx 之前有没到的分片）：立刻 NACK
    if ((int)s.got < (int)fragIdx + 1 && now - s.lastNackTick >= 1) {
        s.lastNackTick = now;
        UdpSendNack(s);
    }
}

static void DrainUdp() {
    if (g.udpSock == INVALID_SOCKET) return;
    uint8_t buf[2048];
    for (int i = 0; i < 512; i++) {
        sockaddr_in from; int fl = sizeof(from);
        int n = recvfrom(g.udpSock, (char*)buf, sizeof(buf), 0, (sockaddr*)&from, &fl);
        if (n < 0) {
            int e = WSAGetLastError();
            if (e == WSAEWOULDBLOCK) break;
            if (e == WSAECONNRESET) continue;
            break;
        }
        if (n >= 4 && !memcmp(buf, "DCQ1", 4)) {
            // UDP 探测：发送端没等到 TCP 握手时来问「你支持 UDP 吗」，直接回 DCU1+端口（不需要已连接）
            uint8_t r[6] = { 0x44, 0x43, 0x55, 0x31, (uint8_t)(gPort & 0xFF), (uint8_t)((gPort >> 8) & 0xFF) };
            sendto(g.udpSock, (const char*)r, 6, 0, (const sockaddr*)&from, fl);
            continue;
        }
        if (g.clientSock == INVALID_SOCKET || g.clientIp == 0 || from.sin_addr.s_addr != g.clientIp) continue; // 没有连接/不是当前发送端 → 丢弃
        HandleUdpDatagram(buf, n, from);
    }
}

// 清理超时帧 + 按序组装送解码（丢包时等 5ms 宽限后跳过并请求关键帧恢复）
static void UdpTick() {
    if (g.clientSock == INVALID_SOCKET) return;
    uint64_t now = GetTickCount64();
    for (int i = 0; i < kUdpSlots; i++) {
        UdpSlot& s = g.udpSlots[i];
        if (!s.used || s.complete) continue;
        if (now - s.firstTick >= 40) { s.used = false; g.udpDrops++; continue; }
        if (now - s.firstTick >= 2 && now - s.lastNackTick >= 8) {
            s.lastNackTick = now;
            UdpSendNack(s);
        }
    }
    if (!g.gotConfig) return;   // 解码器还没初始化（CFG 走 TCP 可能稍晚到）：帧先留在槽里

    // 清理过期槽
    if (g.udpHasSeq) {
        for (int i = 0; i < kUdpSlots; i++) {
            UdpSlot& t = g.udpSlots[i];
            if (t.used && t.seq != g.udpNextSeq && (int32_t)(t.seq - g.udpNextSeq) < 0) t.used = false;
        }
    }
    if (!g.udpHasSeq) {
        int best = -1;
        for (int i = 0; i < kUdpSlots; i++) {
            UdpSlot& t = g.udpSlots[i];
            if (t.used && t.complete && (best < 0 || (int32_t)(t.seq - g.udpSlots[best].seq) < 0)) best = i;
        }
        if (best < 0) return;
        g.udpNextSeq = g.udpSlots[best].seq;
        g.udpHasSeq = true;
        g.udpWaitKey = !g.udpSlots[best].key;
        Log("udp start: first complete seq=%u key=%d frags=%u", g.udpNextSeq, (int)g.udpSlots[best].key, (unsigned)g.udpSlots[best].fragCount);
    }

    for (;;) {
        UdpSlot& s = g.udpSlots[g.udpNextSeq % kUdpSlots];
        bool haveThis = s.used && s.seq == g.udpNextSeq && s.complete;
        // 等关键帧期间：非关键帧/没到的帧直接跳过，不等宽限、不 NACK（反正 P 帧链断了也用不了）
        if (!haveThis && g.udpWaitKey) {
            if (s.used && s.seq == g.udpNextSeq) {
                if (!s.key) { s.used = false; g.udpNextSeq++; g.udpGapSince = 0; continue; }
                // 是关键帧但还没收齐：走下面正常宽限等待重传
            } else {
                // 这一帧完全没到：跳到已存在槽位里最小的更大 seq；一个都没有就等新包
                int best = -1;
                for (int i = 0; i < kUdpSlots; i++) {
                    UdpSlot& t = g.udpSlots[i];
                    if (!t.used) continue;
                    if ((int32_t)(t.seq - g.udpNextSeq) <= 0) continue;
                    if (best < 0 || (int32_t)(t.seq - g.udpSlots[best].seq) < 0) best = i;
                }
                if (best < 0) break;
                g.udpNextSeq = g.udpSlots[best].seq;
                g.udpGapSince = 0;
                continue;
            }
        }
        if (haveThis) {
            g.udpGapSince = 0;
            if (g.udpWaitKey && !s.key) { s.used = false; g.udpNextSeq++; continue; } // 等关键帧期间的非关键帧直接丢
            g.udpWaitKey = false;
            if (s.data.size() >= 24 && !memcmp(s.data.data(), "DCF1", 4)) {
                uint32_t seq = rd32(s.data.data() + 4);
                uint64_t pts = rd64(s.data.data() + 8);
                uint8_t fl = s.data[16];
                uint32_t ln = rd32(s.data.data() + 20);
                if (24 + (size_t)ln <= s.data.size()) {
                    if (g.hasSeq && seq != g.lastSeq + 1) g.seqGap += (uint32_t)(seq - g.lastSeq - 1);
                    g.lastSeq = seq; g.hasSeq = true;
                    g.statBytes += ln + 24;
                    FeedFrame(s.data.data() + 24, ln, pts, (fl & 1) != 0 || s.key);
                }
            }
            g.udpFrames++;
            s.used = false; g.udpNextSeq++;
            // 每次 UdpTick 最多解码 1 帧：立刻回到主循环处理 TCP 键鼠输入（否则连解 3~4 帧会把输入拖后 20~30ms）
            break;
        }
        // nextSeq 缺失/未收齐：若有更新的完整帧在等待，给 10ms 宽限（NACK + 重传 1 个 RTT 实测 3~8ms）
        bool newerComplete = false;
        for (int i = 0; i < kUdpSlots; i++) {
            UdpSlot& t = g.udpSlots[i];
            if (t.used && t.complete && (int32_t)(t.seq - g.udpNextSeq) > 0) { newerComplete = true; break; }
        }
        if (!newerComplete) { g.udpGapSince = 0; break; }
        if (g.udpGapSince == 0) {
            g.udpGapSince = now;
            if (!(s.used && s.seq == g.udpNextSeq)) UdpSendNackAll(g.udpNextSeq);   // 整帧一片都没到：让发送端整帧重发，别等宽限到了直接跳
            break;
        }
        uint64_t grace = (g.udpWaitKey && s.used && s.seq == g.udpNextSeq && s.key) ? 30 : 10;   // 关键帧分片多、还是一次性大突发，多给点重传时间
        if (now - g.udpGapSince < grace) break;
        // 至少给最后一次 NACK 留 8ms 等重传回来（UdpTick 调用粒度可达 15ms，首次 NACK 可能正好和宽限到期落在同一次调用里）
        uint64_t lastNackAt = (s.used && s.seq == g.udpNextSeq) ? s.lastNackTick : 0;
        if (lastNackAt && now - lastNackAt < 8) break;
        uint32_t skipSeq = g.udpNextSeq;
        uint64_t graceMs = now - g.udpGapSince;
        bool hadSlot = s.used && s.seq == skipSeq;
        if (hadSlot) s.used = false;
        Log("udp skip seq=%u after %llums (%s) age=%llu got=%d/%d nackSent=%u lastNackAgo=%llu key=%d", skipSeq, (unsigned long long)graceMs, hadSlot ? "have-slot-incomplete" : "no-slot", (unsigned long long)(hadSlot ? now - s.firstTick : 0), hadSlot ? s.got : 0, hadSlot ? (int)s.fragCount : 0, hadSlot ? s.nackSent : 0, (hadSlot && s.lastNackTick) ? (unsigned long long)(now - s.lastNackTick) : 999, hadSlot ? (int)s.key : -1);
        g.udpDrops++;
        g.udpWaitKey = true;
        UdpRequestKey();      // 丢掉了一帧，P 帧链断了：立刻让发送端补关键帧
        g.udpNextSeq++;
        g.udpGapSince = 0;
    }
}

static void PumpNetwork() {
    if (g.clientSock == INVALID_SOCKET) {
        DrainUdp();   // 没有连接时把 UDP 包丢弃，避免积压成旧帧
        fd_set rd; FD_ZERO(&rd); FD_SET(g.listenSock, &rd);
        timeval tv = { 0, 100 * 1000 };
        int r = select(0, &rd, nullptr, nullptr, &tv);
        if (r > 0 && FD_ISSET(g.listenSock, &rd)) {
            sockaddr_in ca; int cl = sizeof(ca);
            SOCKET s = accept(g.listenSock, (sockaddr*)&ca, &cl);
            if (s != INVALID_SOCKET) {
                u_long nb = 1; ioctlsocket(s, FIONBIO, &nb);
                int one = 1; setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char*)&one, sizeof(one));
                int rcvbuf = 8 * 1024 * 1024; setsockopt(s, SOL_SOCKET, SO_RCVBUF, (const char*)&rcvbuf, sizeof(rcvbuf));
                g.clientSock = s;
                gStreaming = true;
                g.clientIp = ca.sin_addr.s_addr;
                g.rx.clear(); g.rxOff = 0; g.gotConfig = false; g.hasSeq = false; g.seqGap = 0;
                if (g.rx.capacity() < 4 * 1024 * 1024) g.rx.reserve(4 * 1024 * 1024);
                g.statFrames = g.statBytes = g.lastFrames = g.lastBytes = 0;
                g.pendingInputs = 0;
                ResetUdpState();
                // 握手：告诉发送端"我支持 UDP 视频，端口是 gPort"（新发送端收到后视频改走 UDP；老发送端不读，无影响）
                uint8_t hello[6] = { 'D', 'C', 'U', '1', (uint8_t)(gPort & 0xFF), (uint8_t)((gPort >> 8) & 0xFF) };
                send(s, (const char*)hello, sizeof(hello), 0);
                char ip[64] = ""; inet_ntop(AF_INET, &ca.sin_addr, ip, sizeof(ip));
                Log("client connected from %s:%d", ip, ntohs(ca.sin_port));
                // 窗口化模式下到真正有画面时才弹出窗口
                if (!IsWindowVisible(g.hwnd)) {
                    ShowWindow(g.hwnd, SW_SHOW);
                    SetForegroundWindow(g.hwnd);
                }
            }
        }
        return;
    }

    // 读数据
    for (int i = 0; i < 8; i++) {
        uint8_t tmp[65536];
        int n = recv(g.clientSock, (char*)tmp, sizeof(tmp), 0);
        if (n > 0) {
            g.rx.insert(g.rx.end(), tmp, tmp + n);
            if (n < (int)sizeof(tmp)) break;
            continue;
        }
        if (n == 0) { DisconnectClient("eof"); return; }
        int e = WSAGetLastError();
        if (e == WSAEWOULDBLOCK) break;
        if (e == WSAEINTR) continue;
        char buf[64]; snprintf(buf, sizeof(buf), "err=%d", e);
        DisconnectClient(buf);
        return;
    }
    ParseMessages();
    DrainUdp();
    UdpTick();
}

static void UpdateStats() {
    uint64_t now = GetTickCount64();
    if (now - g.lastStatTick < 500) return;
    double dt = (now - g.lastStatTick) / 1000.0;
    g.lastStatTick = now;
    uint64_t df = g.statFrames - g.lastFrames, db = g.statBytes - g.lastBytes;
    g.lastFrames = g.statFrames; g.lastBytes = g.statBytes;
    double fps = df / dt, mbps = db * 8.0 / dt / 1e6;
    if (g.decLatN > 0) g.decLatAvgMs = g.decLatSumMs / g.decLatN;
    if (g.clientSock != INVALID_SOCKET) {
        wchar_t title[320];
        const wchar_t* hdrTag = g.cfgCodec == 1 ? (g.outputHdr10 ? L"  |  HDR10" : L"  |  HDR→SDR") : L"";
        swprintf(title, 320, L"DuoCast  %dx%d@%d  |  %.0f fps  |  %.1f Mbps  |  解码 %.1f ms  |  seq=%u gap=%llu%s%s",
                 g.cfgW, g.cfgH, g.cfgFps, fps, mbps, g.decLatAvgMs, g.lastSeq, (unsigned long long)g.seqGap,
                 g.udpMode ? L"  |  UDP" : L"", hdrTag);
        SetWindowTextW(g.hwnd, title);
        Log("stat: dec=%.0f fps, net=%.1f Mbps, frames=%llu, seqlast=%u, gap=%llu, inputs=%d, decodeLat=%.2fms, udp=%d, flost=%llu, nack=%llu, retx=%llu, keyreq=%llu, dup=%llu, firstnz=%llu, codec=%d, hdrStream=%d, hdrOut=%d",
            fps, mbps, (unsigned long long)g.statFrames, g.lastSeq, (unsigned long long)g.seqGap, g.pendingInputs, g.decLatAvgMs,
            g.udpMode ? 1 : 0, (unsigned long long)g.udpDrops, (unsigned long long)g.udpNacks, (unsigned long long)g.udpRetx, (unsigned long long)g.udpKeyReqs,
            (unsigned long long)g.udpDup, (unsigned long long)g.udpFirstNZ, g.cfgCodec, (int)g.streamHdr, (int)g.outputHdr10);
    }
}

// ---------------------------------------------------------------- window
static bool PickMonitor(int index);
static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_SIZE:
            if (g.swap && (UINT)LOWORD(lp) > 0 && (UINT)HIWORD(lp) > 0) {
                if ((UINT)LOWORD(lp) != g.winW || (UINT)HIWORD(lp) != g.winH) ResizeSwapchain(LOWORD(lp), HIWORD(lp));
            }
            return 0;
        case WM_DISPLAYCHANGE:
            // 分辨率/刷新率/显示器布局变化时，自动重新贴合当前目标显示器（全屏模式）
            if (g.fullscreen && g.hwnd) {
                PickMonitor(gMonitor);
                SetWindowPos(g.hwnd, HWND_TOP, g.monRect.left, g.monRect.top,
                             g.monRect.right - g.monRect.left, g.monRect.bottom - g.monRect.top, SWP_SHOWWINDOW);
            }
            return 0;
        case WM_KEYDOWN:
            if (wp == VK_ESCAPE) { PostQuitMessage(0); return 0; }
            break;
        case WM_CLOSE:
            PostQuitMessage(0);
            return 0;
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

// 检测目标显示器当前是否在 Windows 中开启了 HDR（DXGI_OUTPUT_DESC1.ColorSpace 为 PQ/2020 或 scRGB）
static bool DetectMonitorHdr() {
    ComPtr<IDXGIFactory1> fac;
    if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&fac)))) return false;
    for (UINT ai = 0;; ai++) {
        ComPtr<IDXGIAdapter1> ad;
        if (fac->EnumAdapters1(ai, &ad) == DXGI_ERROR_NOT_FOUND) break;
        for (UINT oi = 0;; oi++) {
            ComPtr<IDXGIOutput> out;
            if (ad->EnumOutputs(oi, &out) == DXGI_ERROR_NOT_FOUND) break;
            DXGI_OUTPUT_DESC od = {};
            out->GetDesc(&od);
            bool match = !gMonDevice.empty() ? (gMonDevice == od.DeviceName)
                                             : (od.DesktopCoordinates.left == g.monRect.left && od.DesktopCoordinates.top == g.monRect.top);
            if (!match) continue;
            ComPtr<IDXGIOutput6> out6;
            if (SUCCEEDED(out.As(&out6))) {
                DXGI_OUTPUT_DESC1 d1 = {};
                if (SUCCEEDED(out6->GetDesc1(&d1))) {
                    bool hdr = d1.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020 ||
                               d1.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709;
                    Log("monitor HDR detect: colorspace=%d minLum=%.2f maxLum=%.0f nits -> %s",
                        (int)d1.ColorSpace, d1.MinLuminance, d1.MaxLuminance, hdr ? "HDR active" : "SDR");
                    return hdr;
                }
            }
            return false;
        }
    }
    return false;
}

static bool PickMonitor(int index) {
    struct MonEntry { RECT rc; wchar_t dev[CCHDEVICENAME]; int refresh; bool primary; };
    std::vector<MonEntry> mons;
    auto cb = [](HMONITOR hm, HDC, LPRECT, LPARAM p) -> BOOL {
        auto* v = (std::vector<MonEntry>*)p;
        MONITORINFOEXW mi = { sizeof(mi) };
        if (GetMonitorInfoW(hm, (MONITORINFO*)&mi)) {
            MonEntry e = {};
            e.rc = mi.rcMonitor;
            wcscpy_s(e.dev, mi.szDevice);
            e.primary = (mi.dwFlags & MONITORINFOF_PRIMARY) != 0;
            DEVMODEW dm = { sizeof(dm) };
            e.refresh = 0;
            if (EnumDisplaySettingsW(mi.szDevice, ENUM_CURRENT_SETTINGS, &dm) && dm.dmDisplayFrequency > 1)
                e.refresh = (int)dm.dmDisplayFrequency;
            if (e.refresh <= 0) e.refresh = 60;
            v->push_back(e);
        }
        return TRUE;
    };
    EnumDisplayMonitors(nullptr, nullptr, cb, (LPARAM)&mons);
    gMonCount = mons.empty() ? 1 : (int)mons.size();
    int idx = 0;
    bool found = false;
    if (!mons.empty()) {
        if (index >= 0 && index < (int)mons.size()) { idx = index; found = true; }
        else {
            for (int i = 0; i < (int)mons.size(); i++) if (mons[i].primary) { idx = i; found = true; break; }
            if (!found) { idx = 0; found = true; }
        }
    }
    if (found) {
        g.monRect = mons[idx].rc;
        gMonRefresh = mons[idx].refresh;
        gMonDevice = mons[idx].dev;
    } else {
        // 枚举失败时的兜底：主屏矩形
        g.monRect = { 0, 0, GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN) };
        gMonRefresh = 60;
        gMonDevice.clear();
    }
    Log("monitor[%d/%d] %ls rect=(%ld,%ld) %ldx%ld@%dHz, virtual=%dx%d+%d+%d", idx, gMonCount,
        gMonDevice.empty() ? L"?" : gMonDevice.c_str(), g.monRect.left, g.monRect.top,
        g.monRect.right - g.monRect.left, g.monRect.bottom - g.monRect.top, gMonRefresh,
        GetSystemMetrics(SM_CXVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN),
        GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN));
    g.monHdrActive = DetectMonitorHdr();
    return true;
}

static bool CreateReceiverWindow(HINSTANCE hInst, bool windowed, int monIdx) {
    WNDCLASSEXW wc = { sizeof(wc) };
    wc.lpfnWndProc = WndProc;
    wc.hInstance = hInst;
    // 应用图标（duocast.rc 里的 ICON 资源 ID=1）：任务栏 / Alt+Tab 显示 DuoCast 图标
    wc.hIcon = (HICON)LoadImageW(hInst, MAKEINTRESOURCEW(1), IMAGE_ICON,
                                 GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON), LR_DEFAULTCOLOR);
    wc.hIconSm = (HICON)LoadImageW(hInst, MAKEINTRESOURCEW(1), IMAGE_ICON,
                                   GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_DEFAULTCOLOR);
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
    wc.lpszClassName = L"DuoCastReceiverWnd";
    if (!RegisterClassExW(&wc)) return false;

    PickMonitor(monIdx);
    int x, y, w, h;
    DWORD style;
    if (windowed) {
        // 默认窗口化：启动时隐藏等待，有发送端连接后才弹出普通可缩放窗口，不抢占/遮挡其他应用
        style = WS_OVERLAPPEDWINDOW;
        RECT wa = { 0, 0, GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN) };
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
        int aw = wa.right - wa.left, ah = wa.bottom - wa.top;
        w = 1280; h = 800;
        if (w > aw * 86 / 100) { w = aw * 86 / 100; h = w * 10 / 16; }
        if (h > ah * 86 / 100) { h = ah * 86 / 100; w = h * 16 / 10; }
        x = wa.left + (aw - w) / 2; y = wa.top + (ah - h) / 2;
    } else {
        style = WS_POPUP | WS_VISIBLE;
        x = g.monRect.left; y = g.monRect.top;
        w = g.monRect.right - g.monRect.left; h = g.monRect.bottom - g.monRect.top;
    }
    g.hwnd = CreateWindowExW(g.topmost ? WS_EX_TOPMOST : 0, wc.lpszClassName, L"DuoCast — 等待 Mac 连接…", style,
                             x, y, w, h, nullptr, nullptr, hInst, nullptr);
    if (!g.hwnd) { Log("CreateWindowEx failed err=%d", GetLastError()); return false; }
    if (!windowed) {
        SetWindowPos(g.hwnd, HWND_TOP, g.monRect.left, g.monRect.top,
                     g.monRect.right - g.monRect.left, g.monRect.bottom - g.monRect.top, SWP_SHOWWINDOW);
        ShowWindow(g.hwnd, SW_SHOW);
        UpdateWindow(g.hwnd);
        SetForegroundWindow(g.hwnd);
    }
    return true;
}

// ---------------------------------------------------------------- LAN discovery responder
// 协议：UDP 广播/单播到 47779，负载 "DCDQ1"；接收端回 "DCDR1" + JSON（设备身份、屏幕、GPU、忙闲状态）。
// Mac 端据此列出同网段内所有安装了 DuoCast 的 Windows 电脑，按设备 ID 区分（换 IP 也不会认错）。
static bool gDiscoveryDisabled = false;
static std::string BuildDiscoveryJson(const sockaddr_in& requester) {
    std::string name = gFriendlyName.empty() ? GetLocalHostname() : gFriendlyName;
    std::string model = GetPcModel();
    std::string ip;
    SOCKET tmp = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (tmp != INVALID_SOCKET) {
        if (connect(tmp, (const sockaddr*)&requester, sizeof(requester)) == 0) {
            sockaddr_in me = {}; int ml = sizeof(me);
            if (getsockname(tmp, (sockaddr*)&me, &ml) == 0) {
                char b[64] = ""; inet_ntop(AF_INET, &me.sin_addr, b, sizeof(b)); ip = b;
            }
        }
        closesocket(tmp);
    }
    int w = g.monRect.right - g.monRect.left, h = g.monRect.bottom - g.monRect.top;
    bool hwCap = g.dxgiMgr != nullptr;
    char buf[2048];
    snprintf(buf, sizeof(buf),
        "{\"v\":1,\"app\":\"DuoCast Windows\",\"ver\":\"1.11.0\",\"id\":\"%s\",\"name\":\"%s\",\"model\":\"%s\","
        "\"ip\":\"%s\",\"port\":%d,\"discoverPort\":%d,\"width\":%d,\"height\":%d,\"refresh\":%d,\"monitors\":%d,"
        "\"gpu\":\"%s\",\"hwdec\":%s,\"busy\":%s,\"hdr\":true,\"hdrEnabled\":%s,\"hdrDisplay\":%s,\"hdrCodecs\":\"hevc-main10\",\"dv\":false}",
        JsonEsc(GetDeviceId()).c_str(), JsonEsc(name).c_str(), JsonEsc(model).c_str(),
        JsonEsc(ip).c_str(), gPort, gDiscoverPort, w, h, gMonRefresh, gMonCount,
        JsonEsc(gGpuName).c_str(), hwCap ? "true" : "false", gStreaming.load() ? "true" : "false",
        gHdrEnabled ? "true" : "false", g.monHdrActive ? "true" : "false");
    return std::string(buf);
}

static void DiscoveryThread() {
    SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) { Log("discovery socket() failed err=%d", WSAGetLastError()); return; }
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char*)&one, sizeof(one));
    int rcvbuf = 64 * 1024;
    setsockopt(s, SOL_SOCKET, SO_RCVBUF, (const char*)&rcvbuf, sizeof(rcvbuf));
    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons((u_short)gDiscoverPort);
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(s, (sockaddr*)&addr, sizeof(addr)) == SOCKET_ERROR) {
        Log("discovery bind udp:%d failed err=%d (LAN auto-discovery disabled)", gDiscoverPort, WSAGetLastError());
        closesocket(s);
        return;
    }
    Log("discovery responder listening on udp:%d (id=%s, name=%s, model=%s)",
        gDiscoverPort, GetDeviceId().c_str(), (gFriendlyName.empty() ? GetLocalHostname() : gFriendlyName).c_str(), GetPcModel().c_str());
    for (;;) {
        sockaddr_in from = {}; int fl = sizeof(from);
        char buf[256];
        int n = recvfrom(s, buf, sizeof(buf), 0, (sockaddr*)&from, &fl);
        if (n < 5) continue;
        if (memcmp(buf, "DCDQ1", 5) != 0) continue;
        std::string json = BuildDiscoveryJson(from);
        std::string pkt = "DCDR1" + json;
        sendto(s, pkt.data(), (int)pkt.size(), 0, (const sockaddr*)&from, fl);
    }
}

int WINAPI wWinMain(HINSTANCE hInst, HINSTANCE, PWSTR, int) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);

    bool windowed = true;   // 默认窗口化；--fullscreen 恢复全屏
    std::wstring logPath;
    int argc = 0; LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    for (int i = 1; i < argc; i++) {
        if (!wcscmp(argv[i], L"--port") && i + 1 < argc) gPort = _wtoi(argv[++i]);
        else if (!wcscmp(argv[i], L"--monitor") && i + 1 < argc) gMonitor = _wtoi(argv[++i]);
        else if (!wcscmp(argv[i], L"--discover-port") && i + 1 < argc) gDiscoverPort = _wtoi(argv[++i]);
        else if (!wcscmp(argv[i], L"--name") && i + 1 < argc) gFriendlyName = WideToUtf8(argv[++i]);
        else if (!wcscmp(argv[i], L"--windowed")) windowed = true;
        else if (!wcscmp(argv[i], L"--fullscreen")) windowed = false;
        else if (!wcscmp(argv[i], L"--noinput")) g.noInput = true;
        else if (!wcscmp(argv[i], L"--topmost")) g.topmost = true;
        else if (!wcscmp(argv[i], L"--no-discover")) gDiscoveryDisabled = true;
        else if (!wcscmp(argv[i], L"--hdr")) gHdrEnabled = 1;
        else if (!wcscmp(argv[i], L"--log") && i + 1 < argc) logPath = argv[++i];
    }
    if (logPath.empty()) {
        // 默认日志放到 %LOCALAPPDATA%\DuoCast\，避免 exe 放桌面时在桌面拉一个日志文件
        wchar_t local[MAX_PATH] = {};
        DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", local, MAX_PATH);
        if (n > 0 && n < MAX_PATH) {
            std::wstring dir = std::wstring(local) + L"\\DuoCast";
            CreateDirectoryW(dir.c_str(), nullptr);
            logPath = dir + L"\\duocast_receiver.log";
        } else {
            wchar_t exe[MAX_PATH]; GetModuleFileNameW(nullptr, exe, MAX_PATH);
            std::wstring p(exe); size_t slash = p.find_last_of(L"\\/");
            logPath = (slash == std::wstring::npos ? L"" : p.substr(0, slash + 1)) + L"duocast_receiver.log";
        }
    }
    gLog = _wfopen(logPath.c_str(), L"w");

    Log("DuoCast receiver starting, port=%d monitor=%d windowed=%d noinput=%d hdr=%d", gPort, gMonitor, (int)windowed, (int)g.noInput, gHdrEnabled);

    CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    MFStartup(MF_VERSION, 0);
    WSADATA wsa; WSAStartup(MAKEWORD(2, 2), &wsa);

    g.fullscreen = !windowed;
    if (!CreateReceiverWindow(hInst, windowed, gMonitor)) return 1;
    if (!InitD3D()) return 1;
    if (!StartListening()) return 1;
    if (!gDiscoveryDisabled) std::thread(DiscoveryThread).detach();
    else Log("discovery responder disabled (--no-discover)");

    // 主循环：收到网络数据立刻处理；空闲时阻塞等待（select），不再用 Sleep(0) 空转把一个核跑满
    MSG msg;
    while (!gQuit) {
        while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) { gQuit = true; break; }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        if (gQuit) break;
        PumpNetwork();
        UpdateStats();
        fd_set rd; FD_ZERO(&rd);
        if (g.clientSock != INVALID_SOCKET) FD_SET(g.clientSock, &rd);
        if (g.udpSock != INVALID_SOCKET) FD_SET(g.udpSock, &rd);
        if (rd.fd_count > 0) {
            // 动态超时：UDP 视频流活跃/有缺口待补时 1ms 精度（保证 NACK/宽限计时）；空闲时 8ms 一次，减少空转唤醒
            bool busy = g.clientSock != INVALID_SOCKET && (g.udpMode || g.udpGapSince != 0);
            if (!busy && g.clientSock != INVALID_SOCKET) {
                for (int i = 0; i < kUdpSlots; i++) {
                    if (g.udpSlots[i].used && !g.udpSlots[i].complete) { busy = true; break; }
                }
            }
            timeval tv = { 0, busy ? 1000 : 8000 };
            select(0, &rd, nullptr, nullptr, &tv);
        } else {
            Sleep(1);
        }
    }

    Log("shutting down");
    DisconnectClient("exit");
    if (g.listenSock != INVALID_SOCKET) closesocket(g.listenSock);
    DestroyDecoder();
    WSACleanup();
    MFShutdown();
    CoUninitialize();
    if (gLog) fclose(gLog);
    return 0;
}

