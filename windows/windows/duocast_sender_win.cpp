// duocast_sender_win.cpp — DuoCast Windows 发送端（Windows → Mac 投屏）
// 采集：DXGI Desktop Duplication（SDR: BGRA；HDR: DuplicateOutput1 请求 FP16 scRGB/BGRA，按屏实际格式）
// 转换：SDR 用 D3D11 VideoProcessor（BGRA → NV12）；HDR 用 Compute Shader（sRGB/scRGB → BT.2020 PQ P010）+ CPU 光标
// 编码：SDR 用 Media Foundation H.264 硬件编码器 MFT；HDR 用 HEVC Main10 10-bit 硬件编码器 MFT（不支持自动回退 SDR）
// 传输：复用 DuoCast 协议（TCP 47777 控制 + DCC1 配置，UDP 视频 DCV1 分片 + NACK/DCK1 重传）

#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <dxgi1_5.h>
#include <d3dcompiler.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <strmif.h>
#include <codecapi.h>
#include <wmcodecdsp.h>
#include <wrl/client.h>

#include <atomic>
#include <cmath>
#include <deque>
#include <mutex>
#include <thread>
#include <vector>
#include <string>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <algorithm>
#include <time.h>

#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "d3dcompiler.lib")
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mf.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "wmcodecdspuuid.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "oleaut32.lib")
#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "winmm.lib")

using Microsoft::WRL::ComPtr;

// ---------------------------------------------------------------- config / logging
static std::string gHost = "192.168.3.19";
static std::string gBindIp;              // --bind-ip：指定出口网卡 IP（有线/雷电直连时避免误走 Wi-Fi）
static int gPort = 47777;
static int gFps = 60;
static int gBitrateMbps = 40;
static int gReqW = 0, gReqH = 0;      // 0 = 显示器原生分辨率
static int gMonitor = 0;
static int gHdr = 0;                  // --hdr: HEVC Main10 10-bit HDR10 (PQ/BT.2020)，默认关；不可用自动回退 SDR
static FILE* gLogFile = nullptr;

static void Log(const char* fmt, ...) {
    char buf[1024];
    SYSTEMTIME st; GetLocalTime(&st);
    int n = snprintf(buf, sizeof(buf), "[%02d:%02d:%02d.%03d] ", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds);
    va_list ap; va_start(ap, fmt);
    vsnprintf(buf + n, sizeof(buf) - n, fmt, ap);
    va_end(ap);
    size_t l = strlen(buf);
    if (l == 0 || buf[l - 1] != '\n') { buf[l++] = '\n'; buf[l] = 0; }
    fputs(buf, stdout); fflush(stdout);
    if (gLogFile) { fputs(buf, gLogFile); fflush(gLogFile); }
}

static inline uint16_t rd16(const uint8_t* p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static inline uint32_t rd32(const uint8_t* p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static inline void put16(uint8_t* p, uint16_t v) { p[0] = (uint8_t)(v & 0xFF); p[1] = (uint8_t)(v >> 8); }
static inline void put32(uint8_t* p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = (uint8_t)((v >> (8 * i)) & 0xFF); }
static inline void put64(uint8_t* p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = (uint8_t)((v >> (8 * i)) & 0xFF); }

// ---------------------------------------------------------------- network globals
static SOCKET gTcp = INVALID_SOCKET;
static SOCKET gUdp = INVALID_SOCKET;
static bool gUdpMode = false;
static sockaddr_in gUdpPeer = {};
static std::atomic<int> gQuit{0};
static std::atomic<int> gNeedKey{1};
static std::atomic<uint32_t> gSeq{0};
static std::atomic<uint64_t> gEncFrames{0}, gCapFrames{0}, gBytesSent{0}, gRetx{0}, gNackReq{0}, gKeyReq{0}, gDrops{0};
static uint64_t gStartTick = 0;

static int tcpSendAll(const uint8_t* p, size_t n) {
    while (n > 0) {
        int r = send(gTcp, (const char*)p, (int)std::min<size_t>(n, 1 << 20), 0);
        if (r <= 0) return -1;
        p += r; n -= (size_t)r;
    }
    return 0;
}

// ---------------------------------------------------------------- UDP transport: queue + history + pacing
static const int kUdpChunk = 1180;
static const uint32_t kUdpMaxFrame = 8u * 1024 * 1024;
static const int kHistSlots = 128;
static const int kMaxQueueFrames = 8;

struct UdpHist {
    uint8_t* data = nullptr;
    uint32_t len = 0;
    uint32_t seq = 0;
    bool valid = false;
};
static UdpHist gHist[kHistSlots];
static std::mutex gHistMutex;

struct SendFrame {
    uint8_t* data = nullptr;   // 24B DCF1 头 + Annex-B
    uint32_t len = 0;
    bool key = false;
    uint64_t enqTick = 0;
};
static std::mutex gQueueMutex;
static std::deque<SendFrame> gQueue;

static double gTbTokens = 262144.0;
static const double kTbBurst = 262144.0;
static uint64_t gTbLastTick = 0;
static double paceBytesPerSec() { return gBitrateMbps * 1e6 / 8.0 * 1.6 + 2.0e6; }
static void paceConsume(size_t bytes) {
    uint64_t now = GetTickCount64();
    if (!gTbLastTick) gTbLastTick = now;
    double dt = (double)(now - gTbLastTick) / 1000.0;
    gTbLastTick = now;
    double rate = paceBytesPerSec();
    gTbTokens += dt * rate;
    if (gTbTokens > kTbBurst) gTbTokens = kTbBurst;
    gTbTokens -= (double)bytes;
    if (gTbTokens < -8.0 * (18 + kUdpChunk)) {
        double waitMs = (-gTbTokens) / rate * 1000.0;
        if (waitMs > 30) waitMs = 30;
        Sleep((DWORD)waitMs);
        gTbLastTick = GetTickCount64();
        gTbTokens = 0;
    }
}

static inline void putUdpHdr(uint8_t* p, uint32_t seq, uint16_t fragIdx, uint16_t fragCount, uint32_t frameLen, bool key, bool retx) {
    memcpy(p, "DCV1", 4);
    p[4] = (uint8_t)((key ? 1 : 0) | (retx ? 2 : 0));
    p[5] = 0;
    put16(p + 6, fragIdx); put16(p + 8, fragCount);
    put32(p + 10, seq); put32(p + 14, frameLen);
}

static void histStore(uint32_t seq, uint8_t* data, uint32_t len) {
    int slot = (int)(seq % kHistSlots);
    std::lock_guard<std::mutex> lk(gHistMutex);
    free(gHist[slot].data);
    gHist[slot].data = data; gHist[slot].len = len; gHist[slot].seq = seq; gHist[slot].valid = true;
}

static void sendUdpFrame(SendFrame& f) {
    const uint8_t* buf = f.data;
    uint32_t len = f.len;
    if (len < 24) { free(f.data); f.data = nullptr; return; }
    uint32_t seq = rd32(buf + 4);
    uint16_t fragCount = (uint16_t)((len + kUdpChunk - 1) / kUdpChunk);
    histStore(seq, f.data, len);
    f.data = nullptr;   // 所有权移交历史环
    std::vector<uint8_t> out(18 + kUdpChunk);
    if (f.key && gTbTokens < kTbBurst) gTbTokens = kTbBurst;
    for (uint16_t i = 0; i < fragCount; i++) {
        size_t off = (size_t)i * kUdpChunk;
        size_t n = len - off; if (n > kUdpChunk) n = kUdpChunk;
        putUdpHdr(out.data(), seq, i, fragCount, len, f.key, false);
        memcpy(out.data() + 18, buf + off, n);
        paceConsume(18 + n);
        if (send(gUdp, (const char*)out.data(), (int)(18 + n), 0) < 0) {
            // 发送失败不计入致命错误
        }
        // 分片节流：避免整帧一次性灌进 Wi-Fi 造成微突发丢包（2560×1600 一帧 15 片、关键帧 144 片）
        // P 帧每 4 片让出 1ms（15 片≈3ms），关键帧每 8 片让出 1ms（144 片≈18ms，远小于 110ms 关键帧重传窗口）
        int batch = f.key ? 8 : 4;
        if (((i + 1) % batch) == 0 && i + 1 < fragCount) Sleep(1);
    }
    gBytesSent += len;
}

static void udpCtrlThread() {
    uint8_t rbuf[2048];
    while (!gQuit.load()) {
        sockaddr_in from; int fl = sizeof(from);
        int n = recvfrom(gUdp, (char*)rbuf, sizeof(rbuf), 0, (sockaddr*)&from, &fl);
        if (n < 0) {
            int e = WSAGetLastError();
            if (e == WSAETIMEDOUT || e == WSAEWOULDBLOCK || e == WSAECONNRESET) continue;
            Sleep(2); continue;
        }
        if (n >= 12 && !memcmp(rbuf, "DCN1", 4)) {
            uint32_t seq = rd32(rbuf + 4);
            uint16_t cnt = rd16(rbuf + 8);
            bool wantAll = (cnt == 0xFFFF);
            if (!wantAll && (cnt == 0 || n < 12 + (int)cnt * 2)) continue;
            gNackReq += wantAll ? 1 : cnt;
            // 在锁内拷出需要重传的分片
            std::vector<uint8_t> outs;
            struct { size_t pos; size_t len; } segs[1024];
            int nseg = 0;
            {
                std::lock_guard<std::mutex> lk(gHistMutex);
                int slot = (int)(seq % kHistSlots);
                if (!gHist[slot].valid || gHist[slot].seq != seq || gHist[slot].len < 24) continue;
                uint32_t len = gHist[slot].len;
                uint16_t fragCount = (uint16_t)((len + kUdpChunk - 1) / kUdpChunk);
                bool key = (gHist[slot].data[16] & 1) != 0;
                uint16_t nreq = wantAll ? (uint16_t)std::min<int>(fragCount, 1024) : cnt;
                for (uint16_t k = 0; k < nreq; k++) {
                    uint16_t idx = wantAll ? k : rd16(rbuf + 12 + k * 2);
                    if (idx >= fragCount) continue;
                    size_t off = (size_t)idx * kUdpChunk;
                    size_t m = len - off; if (m > kUdpChunk) m = kUdpChunk;
                    size_t pos = outs.size();
                    outs.resize(pos + 18 + m);
                    putUdpHdr(outs.data() + pos, seq, idx, fragCount, len, key, true);
                    memcpy(outs.data() + pos + 18, gHist[slot].data + off, m);
                    if (nseg < 1024) { segs[nseg].pos = pos; segs[nseg].len = 18 + m; nseg++; }
                }
            }
            for (int i = 0; i < nseg; i++) {
                if (send(gUdp, (const char*)outs.data() + segs[i].pos, (int)segs[i].len, 0) > 0) gRetx++;
                // 重传也分批节流，避免一次 NACK 触发整帧突发放大丢包
                if (((i + 1) % 8) == 0 && i + 1 < nseg) Sleep(1);
            }
        } else if (n >= 4 && !memcmp(rbuf, "DCK1", 4)) {
            gKeyReq++;
            gNeedKey.store(1);
        }
    }
}

static void netWriterThread() {
    while (!gQuit.load()) {
        SendFrame f = {};
        bool has = false;
        {
            std::lock_guard<std::mutex> lk(gQueueMutex);
            if (!gQueue.empty()) { f = gQueue.front(); gQueue.pop_front(); has = true; }
        }
        if (!has) { Sleep(1); continue; }
        if (gUdpMode && gUdp >= 0) {
            sendUdpFrame(f);
        } else {
            if (tcpSendAll(f.data, f.len) != 0) { gQuit.store(1); }
            else gBytesSent += f.len;
            free(f.data);
        }
    }
}

static void enqueueFrame(SendFrame f) {
    {
        std::lock_guard<std::mutex> lk(gQueueMutex);
        while ((int)gQueue.size() >= kMaxQueueFrames) {
            free(gQueue.front().data);
            gQueue.pop_front();
            gDrops++;
            // 丢帧导致参考链断开：强制下一帧关键帧；但 1.2 秒内最多触发一次，避免“关键帧变大→队列再满→又关键帧”的风暴
            static uint64_t lastDropKeyTick = 0;
            uint64_t nowTick = GetTickCount64();
            if (nowTick - lastDropKeyTick > 1200) {
                lastDropKeyTick = nowTick;
                gNeedKey.store(1);
            }
        }
        gQueue.push_back(f);
    }
}

// ---------------------------------------------------------------- handshake
static bool waitTcpHello(int timeoutMs, uint8_t hello[6]) {
    uint64_t start = GetTickCount64();
    size_t got = 0;
    while (GetTickCount64() - start < (uint64_t)timeoutMs && got < 6 && !gQuit.load()) {
        fd_set rd; FD_ZERO(&rd); FD_SET(gTcp, &rd);
        timeval tv = { 0, 20 * 1000 };
        int r = select(0, &rd, nullptr, nullptr, &tv);
        if (r > 0 && FD_ISSET(gTcp, &rd)) {
            int n = recv(gTcp, (char*)hello + got, (int)(6 - got), 0);
            if (n <= 0) return false;
            got += (size_t)n;
        }
    }
    return got >= 6 && !memcmp(hello, "DCU1", 4);
}

// 把 socket 绑定到指定本机网卡 IP，确保双网卡机器走有线/指定链路
static bool bindLocalSocket(SOCKET s) {
    if (gBindIp.empty()) return true;
    sockaddr_in la = {};
    la.sin_family = AF_INET;
    la.sin_port = 0;
    if (inet_pton(AF_INET, gBindIp.c_str(), &la.sin_addr) != 1) {
        Log("[!] --bind-ip invalid IPv4: %s", gBindIp.c_str());
        return false;
    }
    if (bind(s, (const sockaddr*)&la, sizeof(la)) == SOCKET_ERROR) {
        Log("[!] bind local ip %s failed err=%d", gBindIp.c_str(), WSAGetLastError());
        return false;
    }
    return true;
}

static bool setupTransport(const char* ip) {
    SOCKADDR_IN sa = {};
    sa.sin_family = AF_INET; sa.sin_port = htons((u_short)gPort);
    if (inet_pton(AF_INET, ip, &sa.sin_addr) != 1) { Log("invalid host ip: %s", ip); return false; }
    gTcp = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (gTcp == INVALID_SOCKET) { Log("tcp socket failed"); return false; }
    if (!bindLocalSocket(gTcp)) { return false; }
    int flag = 1; setsockopt(gTcp, IPPROTO_TCP, TCP_NODELAY, (const char*)&flag, sizeof(flag));
    // 连接超时
    u_long nb = 1; ioctlsocket(gTcp, FIONBIO, &nb);
    int cr = connect(gTcp, (sockaddr*)&sa, sizeof(sa));
    if (cr == SOCKET_ERROR) {
        int e = WSAGetLastError();
        if (e != WSAEWOULDBLOCK) { Log("tcp connect failed err=%d", e); return false; }
        fd_set wr; FD_ZERO(&wr); FD_SET(gTcp, &wr);
        timeval tv = { 3, 0 };
        int s = select(0, nullptr, &wr, nullptr, &tv);
        if (s <= 0) { Log("tcp connect timeout"); return false; }
        int soerr = 0; int sl = sizeof(soerr);
        getsockopt(gTcp, SOL_SOCKET, SO_ERROR, (char*)&soerr, &sl);
        if (soerr != 0) { Log("tcp connect refused err=%d", soerr); return false; }
    }
    nb = 0; ioctlsocket(gTcp, FIONBIO, &nb);
    int snd = 1024 * 1024; setsockopt(gTcp, SOL_SOCKET, SO_SNDBUF, (const char*)&snd, sizeof(snd));

    uint8_t hello[6] = {};
    bool ok = waitTcpHello(1500, hello);
    if (!ok) {
        // fallback：UDP DCQ1 探测
        SOCKET probe = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (probe != INVALID_SOCKET) {
            if (bindLocalSocket(probe)) {
                DWORD tvms = 300; setsockopt(probe, SOL_SOCKET, SO_RCVTIMEO, (const char*)&tvms, sizeof(tvms));
                uint8_t q[4] = { 'D', 'C', 'Q', '1' }, a[16];
                for (int i = 0; i < 12 && !ok; i++) {
                    sendto(probe, (const char*)q, 4, 0, (sockaddr*)&sa, sizeof(sa));
                    sockaddr_in from; int fl = sizeof(from);
                    int r = recvfrom(probe, (char*)a, sizeof(a), 0, (sockaddr*)&from, &fl);
                    if (r >= 6 && !memcmp(a, "DCU1", 4)) { memcpy(hello, a, 6); ok = true; }
                }
            }
            closesocket(probe);
        }
    }
    if (ok) {
        int udpPort = hello[4] | (hello[5] << 8);
        gUdp = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (gUdp != INVALID_SOCKET) {
            if (!bindLocalSocket(gUdp)) { closesocket(gUdp); gUdp = INVALID_SOCKET; }
        }
        if (gUdp != INVALID_SOCKET) {
            sockaddr_in ua = sa; ua.sin_port = htons((uint16_t)udpPort);
            if (connect(gUdp, (sockaddr*)&ua, sizeof(ua)) == 0) {
                DWORD tvms = 100; setsockopt(gUdp, SOL_SOCKET, SO_RCVTIMEO, (const char*)&tvms, sizeof(tvms));
                int usnd = 1024 * 1024; setsockopt(gUdp, SOL_SOCKET, SO_SNDBUF, (const char*)&usnd, sizeof(usnd));
                gUdpPeer = ua; gUdpMode = true;
                std::thread(udpCtrlThread).detach();
                Log("UDP 视频通道已建立（端口 %d，分片 %d 字节 + NACK/DCK1 重传）", udpPort, kUdpChunk);
            } else {
                closesocket(gUdp); gUdp = INVALID_SOCKET;
            }
        }
    } else {
        Log("未收到 DCU1（对端不支持 UDP 或版本较旧），回退 TCP 视频传输");
    }
    return true;
}

static void tcpDrainThread() {
    uint8_t buf[2048];
    while (!gQuit.load()) {
        fd_set rd; FD_ZERO(&rd); FD_SET(gTcp, &rd);
        timeval tv = { 0, 200 * 1000 };
        int r = select(0, &rd, nullptr, nullptr, &tv);
        if (r > 0 && FD_ISSET(gTcp, &rd)) {
            int n = recv(gTcp, (char*)buf, sizeof(buf), 0);
            if (n <= 0) { Log("对端关闭了连接"); gQuit.store(1); break; }
        }
    }
}

// ---------------------------------------------------------------- D3D11 capture + NV12 conversion + cursor
struct CursorShape {
    bool valid = false;
    UINT type = 0, width = 0, height = 0, pitch = 0;
    int hotX = 0, hotY = 0;
    std::vector<uint8_t> data;
};

struct Capture {
    ComPtr<ID3D11Device> dev;
    ComPtr<ID3D11DeviceContext> ctx;
    ComPtr<IDXGIOutputDuplication> dupl;
    ComPtr<ID3D11Texture2D> bgraTex;
    ComPtr<ID3D11Texture2D> nv12Tex;
    ComPtr<ID3D11Texture2D> stagingTex;
    ComPtr<ID3D11VideoDevice> vdev;
    ComPtr<ID3D11VideoContext> vctx;
    ComPtr<ID3D11VideoProcessorEnumerator> vpEnum;
    ComPtr<ID3D11VideoProcessor> vp;
    ComPtr<ID3D11VideoProcessorInputView> inView;
    ComPtr<ID3D11VideoProcessorOutputView> outView;

    // HDR 采集链路：源（BGRA8 sRGB 或 FP16 scRGB）→ Compute Shader → Y/UV 10-bit 码值 → CPU 拼 P010
    bool hdrMode = false;
    bool srcFP16 = false;
    ComPtr<ID3D11Texture2D> hdrCopyTex;
    ComPtr<ID3D11ShaderResourceView> hdrCopySrv;
    ComPtr<ID3D11ComputeShader> csY, csUV;
    ComPtr<ID3D11Buffer> hdrCb;
    ComPtr<ID3D11SamplerState> hdrSamp;
    ComPtr<ID3D11Texture2D> yOutTex, uvOutTex, yStageTex, uvStageTex;
    ComPtr<ID3D11UnorderedAccessView> yUav, uvUav;

    int srcW = 0, srcH = 0, outW = 0, outH = 0;
    RECT desktopRect = {};
    std::vector<uint8_t> nv12;   // SDR：CPU 连续 NV12（Y: w*h, UV: w*h/2）
    std::vector<uint8_t> p010;   // HDR：CPU 连续 P010（Y: w*h*2, UV: w*h）
    CursorShape cursor;

    size_t frameBytes() const { return hdrMode ? (size_t)outW * outH * 3 : (size_t)outW * outH * 3 / 2; }

    void resetAll() {
        dupl.Reset(); bgraTex.Reset(); nv12Tex.Reset(); stagingTex.Reset(); vp.Reset(); vpEnum.Reset(); inView.Reset(); outView.Reset(); vdev.Reset(); vctx.Reset();
        hdrCopyTex.Reset(); hdrCopySrv.Reset(); csY.Reset(); csUV.Reset(); hdrCb.Reset(); hdrSamp.Reset();
        yOutTex.Reset(); uvOutTex.Reset(); yStageTex.Reset(); uvStageTex.Reset(); yUav.Reset(); uvUav.Reset();
        dev.Reset(); ctx.Reset();
        nv12.clear(); p010.clear(); cursor = CursorShape(); srcW = srcH = outW = outH = 0; desktopRect = {};
    }

    bool init(int monitorIndex, int reqW, int reqH, bool hdr) {
        hdrMode = hdr;
        ComPtr<IDXGIFactory1> factory;
        if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) { Log("CreateDXGIFactory1 failed"); return false; }
        int idx = 0;
        for (UINT ai = 0;; ai++) {
            ComPtr<IDXGIAdapter1> adapter;
            if (factory->EnumAdapters1(ai, &adapter) == DXGI_ERROR_NOT_FOUND) break;
            for (UINT oi = 0;; oi++) {
                ComPtr<IDXGIOutput> output;
                if (adapter->EnumOutputs(oi, &output) == DXGI_ERROR_NOT_FOUND) break;
                if (idx == monitorIndex) {
                    DXGI_OUTPUT_DESC od; output->GetDesc(&od);
                    srcW = od.DesktopCoordinates.right - od.DesktopCoordinates.left;
                    srcH = od.DesktopCoordinates.bottom - od.DesktopCoordinates.top;
                    desktopRect = od.DesktopCoordinates;
                    outW = reqW > 0 ? reqW : srcW;
                    outH = reqH > 0 ? reqH : srcH;
                    outW &= ~1; outH &= ~1;
                    if (outW < 320) outW = srcW; if (outH < 240) outH = srcH;
                    D3D_FEATURE_LEVEL fl;
                    HRESULT hr = D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0, nullptr, 0, D3D11_SDK_VERSION, &dev, &fl, &ctx);
                    if (FAILED(hr)) { Log("D3D11CreateDevice failed hr=%08X", hr); return false; }
                    ComPtr<IDXGIOutput1> out1;
                    output.As(&out1);
                    if (hdrMode) {
                        // 请求 FP16 scRGB（HDR 屏）优先、BGRA8（SDR 屏）兜底；实际格式由系统按显示器 HDR 状态决定
                        ComPtr<IDXGIOutput5> out5;
                        DXGI_FORMAT fmts[2] = { DXGI_FORMAT_R16G16B16A16_FLOAT, DXGI_FORMAT_B8G8R8A8_UNORM };
                        hr = E_NOINTERFACE;
                        if (SUCCEEDED(output.As(&out5))) hr = out5->DuplicateOutput1(dev.Get(), 0, 2, fmts, &dupl);
                        if (FAILED(hr)) { Log("DuplicateOutput1(HDR) failed hr=%08X (monitor %d)", hr, monitorIndex); return false; }
                    } else {
                        hr = out1->DuplicateOutput(dev.Get(), &dupl);
                        if (FAILED(hr)) { Log("DuplicateOutput failed hr=%08X (monitor %d)", hr, monitorIndex); return false; }
                    }
                    Log("capture: %s %dx%d -> %dx%d (monitor=%d%s)", (const char*)od.DeviceName, srcW, srcH, outW, outH, monitorIndex, hdrMode ? ", HDR request" : "");
                    if (hdrMode) return initHdrPipeline();
                    return initPipeline();
                }
                idx++;
            }
        }
        Log("monitor index %d not found", monitorIndex);
        return false;
    }

    // ---- HDR: Compute Shader 转换（BT.709/sRGB 或 scRGB → BT.2020/PQ → 10-bit limited YCbCr）----
    static const char* kHdrShaderSrc() {
        return R"HLSL(
Texture2D<float4> srcTex : register(t0);
SamplerState samp : register(s0);
RWTexture2D<uint> outY : register(u0);
RWTexture2D<uint2> outUV : register(u1);
cbuffer P : register(b0) { float srcW; float srcH; float dstW; float dstH; int mode; int pad0; int pad1; int pad2; };

float3 linearNits(float4 c) {
    float3 s = max(c.rgb, 0.0);
    if (mode == 1) return s * 80.0;                 // scRGB：1.0 = 80 nits（线性）
    float3 l = float3(
        s.r <= 0.04045 ? s.r / 12.92 : pow((s.r + 0.055) / 1.055, 2.4),
        s.g <= 0.04045 ? s.g / 12.92 : pow((s.g + 0.055) / 1.055, 2.4),
        s.b <= 0.04045 ? s.b / 12.92 : pow((s.b + 0.055) / 1.055, 2.4));
    return l * 203.0;                               // SDR 白映射到 BT.2408 参考白 203 nits
}
float3 pqEncode(float3 nits) {
    float3 x = max(nits / 10000.0, 0.0);
    float3 y = pow(x, 0.1593017578125);
    float3 num = 0.8359375 + 18.8515625 * y;
    float3 den = 1.0 + 18.6875 * y;
    return pow(num / den, 78.84375);
}
uint3 toYccCode(float4 c) {
    float3 lin = linearNits(c);
    // BT.709 → BT.2020（线性光域），再逐通道 PQ 编码
    float3 b2020 = float3(
        0.6274 * lin.r + 0.3293 * lin.g + 0.0433 * lin.b,
        0.0691 * lin.r + 0.9195 * lin.g + 0.0114 * lin.b,
        0.0164 * lin.r + 0.0880 * lin.g + 0.8956 * lin.b);
    float3 p = pqEncode(b2020);
    // BT.2020 非恒定亮度 YCbCr（limited range：Y 64..940, C 64..960）
    float yy = 0.2627 * p.r + 0.6780 * p.g + 0.0593 * p.b;
    float cb = (p.b - yy) / 1.8814;
    float cr = (p.r - yy) / 1.4746;
    uint3 code;
    code.x = (uint)clamp(round((64.0 + 876.0 * yy) / 1023.0 * 1023.0), 0.0, 1023.0);
    code.y = (uint)clamp(round((512.0 + 896.0 * cb) / 1023.0 * 1023.0), 0.0, 1023.0);
    code.z = (uint)clamp(round((512.0 + 896.0 * cr) / 1023.0 * 1023.0), 0.0, 1023.0);
    return code;
}
float3 sampleYccCode(int2 px) {
    float2 uv = (float2(px) + 0.5) / float2(dstW, dstH);
    float4 c = srcTex.SampleLevel(samp, uv, 0);
    return (float3)toYccCode(c);
}
[numthreads(8, 8, 1)] void CSY(uint3 id : SV_DispatchThreadID) {
    if (id.x >= (uint)dstW || id.y >= (uint)dstH) return;
    float3 v = sampleYccCode(int2(id.xy));
    outY[id.xy] = (uint)clamp(round(v.x), 0.0, 1023.0);
}
[numthreads(8, 8, 1)] void CSUV(uint3 id : SV_DispatchThreadID) {
    if (id.x >= (uint)(dstW * 0.5) || id.y >= (uint)(dstH * 0.5)) return;
    int2 p = int2(id.xy) * 2;
    float3 a = sampleYccCode(p);
    float3 b = sampleYccCode(p + int2(1, 0));
    float3 c = sampleYccCode(p + int2(0, 1));
    float3 d = sampleYccCode(p + int2(1, 1));
    float2 uv = (a.yz + b.yz + c.yz + d.yz) * 0.25;
    outUV[id.xy] = uint2((uint)clamp(round(uv.x), 0.0, 1023.0), (uint)clamp(round(uv.y), 0.0, 1023.0));
}
)HLSL";
    }

    bool compileCS(const char* entry, ComPtr<ID3D11ComputeShader>& out) {
        ID3DBlob* blob = nullptr; ID3DBlob* err = nullptr;
        HRESULT hr = D3DCompile(kHdrShaderSrc(), strlen(kHdrShaderSrc()), "duocast_hdr.hlsl", nullptr, nullptr,
                                entry, "cs_5_0", D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &blob, &err);
        if (FAILED(hr) || !blob) {
            Log("D3DCompile(%s) failed hr=%08X: %s", entry, hr, err ? (const char*)err->GetBufferPointer() : "");
            if (err) err->Release();
            if (blob) blob->Release();
            return false;
        }
        hr = dev->CreateComputeShader(blob->GetBufferPointer(), blob->GetBufferSize(), nullptr, &out);
        blob->Release();
        if (err) err->Release();
        if (FAILED(hr)) { Log("CreateComputeShader(%s) failed hr=%08X", entry, hr); return false; }
        return true;
    }

    bool initHdrPipeline() {
        if (!compileCS("CSY", csY) || !compileCS("CSUV", csUV)) return false;
        D3D11_BUFFER_DESC cbd = {};
        cbd.ByteWidth = 64; cbd.Usage = D3D11_USAGE_DYNAMIC; cbd.BindFlags = D3D11_BIND_CONSTANT_BUFFER; cbd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
        if (FAILED(dev->CreateBuffer(&cbd, nullptr, &hdrCb))) { Log("CreateBuffer hdrCb failed"); return false; }
        D3D11_SAMPLER_DESC sd = {};
        sd.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
        sd.AddressU = sd.AddressV = sd.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
        sd.MaxLOD = D3D11_FLOAT32_MAX;
        if (FAILED(dev->CreateSamplerState(&sd, &hdrSamp))) { Log("CreateSamplerState failed"); return false; }

        auto makeOut = [&](UINT w, UINT h, DXGI_FORMAT fmt, ComPtr<ID3D11Texture2D>& tex, ComPtr<ID3D11Texture2D>& stage, ComPtr<ID3D11UnorderedAccessView>& uav) -> bool {
            D3D11_TEXTURE2D_DESC td = {};
            td.Width = w; td.Height = h; td.MipLevels = 1; td.ArraySize = 1; td.Format = fmt; td.SampleDesc.Count = 1;
            td.Usage = D3D11_USAGE_DEFAULT; td.BindFlags = D3D11_BIND_UNORDERED_ACCESS | D3D11_BIND_SHADER_RESOURCE;
            if (FAILED(dev->CreateTexture2D(&td, nullptr, &tex))) return false;
            if (FAILED(dev->CreateUnorderedAccessView(tex.Get(), nullptr, &uav))) return false;
            td.Usage = D3D11_USAGE_STAGING; td.BindFlags = 0; td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
            if (FAILED(dev->CreateTexture2D(&td, nullptr, &stage))) return false;
            return true;
        };
        if (!makeOut((UINT)outW, (UINT)outH, DXGI_FORMAT_R16_UINT, yOutTex, yStageTex, yUav)) { Log("create HDR Y textures failed"); return false; }
        if (!makeOut((UINT)(outW / 2), (UINT)(outH / 2), DXGI_FORMAT_R16G16_UINT, uvOutTex, uvStageTex, uvUav)) { Log("create HDR UV textures failed"); return false; }
        p010.resize(frameBytes());
        return true;
    }

    void uploadHdrCb(int mode) {
        D3D11_MAPPED_SUBRESOURCE m = {};
        if (SUCCEEDED(ctx->Map(hdrCb.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) {
            float* f = (float*)m.pData;
            f[0] = (float)srcW; f[1] = (float)srcH; f[2] = (float)outW; f[3] = (float)outH;
            int* iv = (int*)(f + 4);
            iv[0] = mode; iv[1] = iv[2] = iv[3] = 0;
            ctx->Unmap(hdrCb.Get(), 0);
        }
    }

    // sRGB 光标颜色 → BT.2020/PQ 10-bit limited YCbCr 码值（HDR 画面上叠加光标用）
    static void srgbCursorToPqCode(double r, double g, double b, int& yc, int& cbc, int& crc) {
        auto lin = [](double s) { return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4); };
        double lr = lin(r / 255.0) * 203.0, lg = lin(g / 255.0) * 203.0, lb = lin(b / 255.0) * 203.0;
        double r2 = 0.6274 * lr + 0.3293 * lg + 0.0433 * lb;
        double g2 = 0.0691 * lr + 0.9195 * lg + 0.0114 * lb;
        double b2 = 0.0164 * lr + 0.0880 * lg + 0.8956 * lb;
        auto pq = [](double nits) {
            double x = nits > 0.0 ? nits / 10000.0 : 0.0;
            double y = pow(x, 0.1593017578125);
            return pow((0.8359375 + 18.8515625 * y) / (1.0 + 18.6875 * y), 78.84375);
        };
        double pr = pq(r2), pg = pq(g2), pb = pq(b2);
        double yy = 0.2627 * pr + 0.6780 * pg + 0.0593 * pb;
        double cb = (pb - yy) / 1.8814, cr = (pr - yy) / 1.4746;
        yc = (int)llround(64 + 876 * yy);
        cbc = (int)llround(512 + 896 * cb);
        crc = (int)llround(512 + 896 * cr);
        if (yc < 0) yc = 0; if (yc > 1023) yc = 1023;
        if (cbc < 0) cbc = 0; if (cbc > 1023) cbc = 1023;
        if (crc < 0) crc = 0; if (crc > 1023) crc = 1023;
    }

    void drawCursorP010(std::vector<uint8_t>& buf, CursorShape& cs, POINT pos) {
        if (cs.width == 0 || cs.height == 0 || cs.data.empty()) return;
        double sx = (double)outW / (double)srcW, sy = (double)outH / (double)srcH;
        int px = (int)llround((pos.x - desktopRect.left) * sx) - (int)llround(cs.hotX * sx);
        int py = (int)llround((pos.y - desktopRect.top) * sy) - (int)llround(cs.hotY * sy);
        int cw = (int)llround(cs.width * sx), ch = (int)llround(cs.height * sy);
        if (cw <= 0 || ch <= 0 || cw > 512 || ch > 512) return;
        int srcH = cs.height;
        if (cs.type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME) srcH = cs.height / 2;
        uint16_t* yPlane = (uint16_t*)buf.data();
        uint16_t* uvPlane = yPlane + (size_t)outW * outH;
        for (int y = 0; y < ch; y++) {
            int dy = py + y;
            if (dy < 0 || dy >= outH) continue;
            int syi = y * srcH / ch;
            for (int x = 0; x < cw; x++) {
                int dx = px + x;
                if (dx < 0 || dx >= outW) continue;
                int sxi = x * (int)cs.width / cw;
                uint8_t r = 0, g = 0, b = 0, a = 255;
                if (cs.type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_COLOR || cs.type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MASKED_COLOR) {
                    size_t off = (size_t)syi * cs.pitch + (size_t)sxi * 4;
                    if (off + 3 >= cs.data.size()) continue;
                    b = cs.data[off]; g = cs.data[off + 1]; r = cs.data[off + 2]; a = cs.data[off + 3];
                    if (cs.type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MASKED_COLOR && a == 255) a = 255;
                    if (a == 0) continue;
                } else if (cs.type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME) {
                    int byteOff = (size_t)syi * cs.pitch + (sxi >> 3);
                    if (byteOff >= (int)cs.data.size()) continue;
                    int bit = 7 - (sxi & 7);
                    bool andBit = (cs.data[byteOff] >> bit) & 1;
                    int xorOff = (size_t)(syi + srcH) * cs.pitch + (sxi >> 3);
                    if (xorOff >= (int)cs.data.size()) continue;
                    bool xorBit = (cs.data[xorOff] >> bit) & 1;
                    if (andBit && !xorBit) continue;
                    if (andBit && xorBit) {
                        uint16_t* yp = yPlane + (size_t)dy * outW + dx;
                        int cur = (*yp >> 6) & 0x3FF;
                        cur = (int)clamp8(235 - cur + 16);
                        *yp = (uint16_t)(cur << 6);
                        continue;
                    }
                    r = g = b = xorBit ? 255 : 0; a = 255;
                } else continue;
                int cy, cbc, crc;
                srgbCursorToPqCode(r, g, b, cy, cbc, crc);
                double al = a / 255.0;
                uint16_t* yp = yPlane + (size_t)dy * outW + dx;
                int oldY = (*yp >> 6) & 0x3FF;
                int ny = (int)llround(oldY * (1 - al) + cy * al);
                if (ny < 0) ny = 0; if (ny > 1023) ny = 1023;
                *yp = (uint16_t)(ny << 6);
                if ((dx & 1) == 0 && (dy & 1) == 0) {
                    size_t uoff = (size_t)(dy / 2) * outW + (size_t)(dx & ~1);
                    uint16_t* up = uvPlane + uoff;
                    int oldU = (up[0] >> 6) & 0x3FF, oldV = (up[1] >> 6) & 0x3FF;
                    int nu = (int)llround(oldU * (1 - al) + cbc * al), nv = (int)llround(oldV * (1 - al) + crc * al);
                    if (nu < 0) nu = 0; if (nu > 1023) nu = 1023;
                    if (nv < 0) nv = 0; if (nv > 1023) nv = 1023;
                    up[0] = (uint16_t)(nu << 6); up[1] = (uint16_t)(nv << 6);
                }
            }
        }
    }

    bool grabHdr(std::vector<uint8_t>& out, CursorShape& outCursor, bool& cursorVisible, POINT& cursorPos) {
        outCursor = cursor;
        DXGI_OUTDUPL_FRAME_INFO fi = {};
        ComPtr<IDXGIResource> res;
        HRESULT hr = dupl->AcquireNextFrame(0, &fi, &res);
        if (hr == DXGI_ERROR_WAIT_TIMEOUT) return false;
        if (FAILED(hr)) {
            if (hr == DXGI_ERROR_ACCESS_LOST || hr == DXGI_ERROR_INVALID_CALL) {
                Log("desktop duplication(HDR) lost hr=%08X, reinit", hr);
                Sleep(500);
                resetAll();
                init(gMonitor, gReqW, gReqH, gHdr != 0);
            }
            return false;
        }
        ComPtr<ID3D11Texture2D> srcTex;
        res.As(&srcTex);
        if (fi.PointerShapeBufferSize > 0 || !cursor.valid) {
            UINT req = 0;
            std::vector<uint8_t> buf(std::max<UINT>(fi.PointerShapeBufferSize, 64 * 1024));
            DXGI_OUTDUPL_POINTER_SHAPE_INFO si = {};
            if (SUCCEEDED(dupl->GetFramePointerShape((UINT)buf.size(), buf.data(), &req, &si))) {
                cursor.valid = true; cursor.type = si.Type; cursor.width = si.Width; cursor.height = si.Height; cursor.pitch = si.Pitch;
                cursor.hotX = si.HotSpot.x; cursor.hotY = si.HotSpot.y;
                cursor.data.assign(buf.begin(), buf.begin() + std::min<size_t>(buf.size(), std::max<UINT>(req, si.Height * si.Pitch)));
                outCursor = cursor;
            }
        }
        cursorVisible = fi.PointerPosition.Visible != FALSE;
        cursorPos = fi.PointerPosition.Position;
        if (!srcTex || !dupl) { dupl->ReleaseFrame(); return false; }
        D3D11_TEXTURE2D_DESC sdsc = {};
        srcTex->GetDesc(&sdsc);
        DXGI_FORMAT fmt = sdsc.Format;
        bool isFP16 = (fmt == DXGI_FORMAT_R16G16B16A16_FLOAT);
        if (!hdrCopyTex || !hdrCopySrv || sdsc.Width != srcW || sdsc.Height != srcH || isFP16 != srcFP16) {
            hdrCopyTex.Reset(); hdrCopySrv.Reset();
            D3D11_TEXTURE2D_DESC td = sdsc;
            td.MipLevels = 1; td.ArraySize = 1; td.SampleDesc.Count = 1;
            td.Usage = D3D11_USAGE_DEFAULT; td.BindFlags = D3D11_BIND_SHADER_RESOURCE; td.CPUAccessFlags = 0; td.MiscFlags = 0;
            if (FAILED(dev->CreateTexture2D(&td, nullptr, &hdrCopyTex))) { Log("create HDR copy texture failed fmt=%d", (int)fmt); dupl->ReleaseFrame(); return false; }
            D3D11_SHADER_RESOURCE_VIEW_DESC svd = {};
            svd.Format = fmt; svd.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D; svd.Texture2D.MipLevels = 1;
            if (FAILED(dev->CreateShaderResourceView(hdrCopyTex.Get(), &svd, &hdrCopySrv))) { Log("create HDR copy SRV failed fmt=%d", (int)fmt); dupl->ReleaseFrame(); return false; }
            srcFP16 = isFP16;
            Log("HDR capture frame format: %s (%ux%u)", isFP16 ? "R16G16B16A16_FLOAT scRGB" : "BGRA8 sRGB", sdsc.Width, sdsc.Height);
        }
        ctx->CopyResource(hdrCopyTex.Get(), srcTex.Get());
        dupl->ReleaseFrame();

        uploadHdrCb(srcFP16 ? 1 : 0);
        ID3D11ShaderResourceView* srvs[] = { hdrCopySrv.Get() };
        ID3D11SamplerState* samps[] = { hdrSamp.Get() };
        ID3D11Buffer* cbs[] = { hdrCb.Get() };
        ctx->CSSetShaderResources(0, 1, srvs);
        ctx->CSSetSamplers(0, 1, samps);
        ctx->CSSetConstantBuffers(0, 1, cbs);

        ID3D11UnorderedAccessView* uavs[1];
        ctx->CSSetShader(csY.Get(), nullptr, 0);
        uavs[0] = yUav.Get(); ctx->CSSetUnorderedAccessViews(0, 1, uavs, nullptr);
        ctx->Dispatch((UINT)((outW + 7) / 8), (UINT)((outH + 7) / 8), 1);
        ID3D11UnorderedAccessView* none[1] = { nullptr };
        ctx->CSSetUnorderedAccessViews(0, 1, none, nullptr);

        ctx->CSSetShader(csUV.Get(), nullptr, 0);
        uavs[0] = uvUav.Get(); ctx->CSSetUnorderedAccessViews(0, 1, uavs, nullptr);
        ctx->Dispatch((UINT)((outW / 2 + 7) / 8), (UINT)((outH / 2 + 7) / 8), 1);
        ctx->CSSetUnorderedAccessViews(0, 1, none, nullptr);
        ctx->CSSetShader(nullptr, nullptr, 0);
        ID3D11ShaderResourceView* nullSrv[1] = { nullptr };
        ctx->CSSetShaderResources(0, 1, nullSrv);

        ctx->CopyResource(yStageTex.Get(), yOutTex.Get());
        ctx->CopyResource(uvStageTex.Get(), uvOutTex.Get());

        D3D11_MAPPED_SUBRESOURCE my = {}, muv = {};
        if (FAILED(ctx->Map(yStageTex.Get(), 0, D3D11_MAP_READ, 0, &my))) return false;
        if (FAILED(ctx->Map(uvStageTex.Get(), 0, D3D11_MAP_READ, 0, &muv))) { ctx->Unmap(yStageTex.Get(), 0); return false; }
        if (out.size() < frameBytes()) out.resize(frameBytes());
        uint16_t* yDst = (uint16_t*)out.data();
        for (int y = 0; y < outH; y++) {
            const uint16_t* row = (const uint16_t*)((const uint8_t*)my.pData + (size_t)y * my.RowPitch);
            for (int x = 0; x < outW; x++) yDst[(size_t)y * outW + x] = (uint16_t)((row[x] & 0x3FF) << 6);
        }
        uint16_t* uvDst = yDst + (size_t)outW * outH;
        for (int y = 0; y < outH / 2; y++) {
            const uint32_t* row = (const uint32_t*)((const uint8_t*)muv.pData + (size_t)y * muv.RowPitch);
            for (int x = 0; x < outW / 2; x++) {
                uint32_t v = row[x];
                uvDst[(size_t)y * outW + (size_t)x * 2] = (uint16_t)((v & 0x3FF) << 6);
                uvDst[(size_t)y * outW + (size_t)x * 2 + 1] = (uint16_t)(((v >> 16) & 0x3FF) << 6);
            }
        }
        ctx->Unmap(uvStageTex.Get(), 0);
        ctx->Unmap(yStageTex.Get(), 0);

        if (cursorVisible && cursor.valid) drawCursorP010(out, outCursor, cursorPos);
        return true;
    }

    bool initPipeline() {
        // 复制纹理（BGRA）
        D3D11_TEXTURE2D_DESC td = {};
        td.Width = srcW; td.Height = srcH; td.MipLevels = 1; td.ArraySize = 1;
        td.Format = DXGI_FORMAT_B8G8R8A8_UNORM; td.SampleDesc.Count = 1;
        td.Usage = D3D11_USAGE_DEFAULT; td.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
        if (FAILED(dev->CreateTexture2D(&td, nullptr, &bgraTex))) { Log("CreateTexture2D bgra failed"); return false; }

        // 输出 NV12 纹理
        D3D11_TEXTURE2D_DESC nd = {};
        nd.Width = outW; nd.Height = outH; nd.MipLevels = 1; nd.ArraySize = 1;
        nd.Format = DXGI_FORMAT_NV12; nd.SampleDesc.Count = 1;
        nd.Usage = D3D11_USAGE_DEFAULT; nd.BindFlags = D3D11_BIND_RENDER_TARGET;
        if (FAILED(dev->CreateTexture2D(&nd, nullptr, &nv12Tex))) { Log("CreateTexture2D nv12 failed"); return false; }

        D3D11_TEXTURE2D_DESC sd = nd;
        sd.Usage = D3D11_USAGE_STAGING; sd.BindFlags = 0; sd.CPUAccessFlags = D3D11_CPU_ACCESS_READ; sd.MiscFlags = 0;
        if (FAILED(dev->CreateTexture2D(&sd, nullptr, &stagingTex))) { Log("CreateTexture2D staging failed"); return false; }

        if (FAILED(dev.As(&vdev)) || FAILED(ctx.As(&vctx))) { Log("D3D11 video device/context unavailable"); return false; }
        D3D11_VIDEO_PROCESSOR_CONTENT_DESC cd = {};
        cd.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
        cd.InputWidth = srcW; cd.InputHeight = srcH;
        cd.OutputWidth = outW; cd.OutputHeight = outH;
        cd.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;
        if (FAILED(vdev->CreateVideoProcessorEnumerator(&cd, &vpEnum))) { Log("CreateVideoProcessorEnumerator failed"); return false; }
        if (FAILED(vdev->CreateVideoProcessor(vpEnum.Get(), 0, &vp))) { Log("CreateVideoProcessor failed"); return false; }

        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivd = {};
        ivd.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        ivd.Texture2D.MipSlice = 0; ivd.Texture2D.ArraySlice = 0;
        if (FAILED(vdev->CreateVideoProcessorInputView(bgraTex.Get(), vpEnum.Get(), &ivd, &inView))) { Log("CreateVPInputView failed"); return false; }
        D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ovd = {};
        ovd.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
        if (FAILED(vdev->CreateVideoProcessorOutputView(nv12Tex.Get(), vpEnum.Get(), &ovd, &outView))) { Log("CreateVPOutputView failed"); return false; }

        RECT r = { 0, 0, srcW, srcH };
        RECT ro = { 0, 0, outW, outH };
        vctx->VideoProcessorSetStreamFrameFormat(vp.Get(), 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
        vctx->VideoProcessorSetStreamSourceRect(vp.Get(), 0, TRUE, &r);
        vctx->VideoProcessorSetStreamDestRect(vp.Get(), 0, TRUE, &ro);
        vctx->VideoProcessorSetOutputTargetRect(vp.Get(), TRUE, &ro);
        // BGRA 桌面是全范围 RGB，输出转 BT.709 limited-range NV12
        D3D11_VIDEO_PROCESSOR_COLOR_SPACE inCs = {};
        inCs.Usage = 0; inCs.RGB_Range = 0; inCs.YCbCr_Matrix = 1; inCs.Nominal_Range = 0;
        D3D11_VIDEO_PROCESSOR_COLOR_SPACE outCs = {};
        outCs.Usage = 0; outCs.RGB_Range = 0; outCs.YCbCr_Matrix = 1; outCs.Nominal_Range = 1;
        vctx->VideoProcessorSetStreamColorSpace(vp.Get(), 0, &inCs);
        vctx->VideoProcessorSetOutputColorSpace(vp.Get(), &outCs);

        nv12.resize((size_t)outW * outH * 3 / 2);
        return true;
    }

    bool grab(std::vector<uint8_t>& out, CursorShape& outCursor, bool& cursorVisible, POINT& cursorPos) {
        if (hdrMode) return grabHdr(out, outCursor, cursorVisible, cursorPos);
        outCursor = cursor;
        DXGI_OUTDUPL_FRAME_INFO fi = {};
        ComPtr<IDXGIResource> res;
        HRESULT hr = dupl->AcquireNextFrame(0, &fi, &res);
        if (hr == DXGI_ERROR_WAIT_TIMEOUT) return false;
        if (FAILED(hr)) {
            if (hr == DXGI_ERROR_ACCESS_LOST || hr == DXGI_ERROR_INVALID_CALL) {
                Log("desktop duplication lost hr=%08X, reinit", hr);
                Sleep(500);
                // 重建设备与复制会话
                resetAll();
                init(gMonitor, gReqW, gReqH, hdrMode);
            }
            return false;
        }
        ComPtr<ID3D11Texture2D> srcTex;
        res.As(&srcTex);
        if (fi.PointerShapeBufferSize > 0 || !cursor.valid) {
            UINT req = 0;
            std::vector<uint8_t> buf(std::max<UINT>(fi.PointerShapeBufferSize, 64 * 1024));
            DXGI_OUTDUPL_POINTER_SHAPE_INFO si = {};
            if (SUCCEEDED(dupl->GetFramePointerShape((UINT)buf.size(), buf.data(), &req, &si))) {
                cursor.valid = true; cursor.type = si.Type; cursor.width = si.Width; cursor.height = si.Height; cursor.pitch = si.Pitch;
                cursor.hotX = si.HotSpot.x; cursor.hotY = si.HotSpot.y;
                cursor.data.assign(buf.begin(), buf.begin() + std::min<size_t>(buf.size(), std::max<UINT>(req, si.Height * si.Pitch)));
                outCursor = cursor;
            }
        }
        cursorVisible = fi.PointerPosition.Visible != FALSE;
        cursorPos = fi.PointerPosition.Position;

        if (!bgraTex || !dupl) { dupl->ReleaseFrame(); return false; }
        ctx->CopyResource(bgraTex.Get(), srcTex.Get());
        dupl->ReleaseFrame();

        // GPU BGRA -> NV12
        D3D11_VIDEO_PROCESSOR_STREAM st = {};
        st.Enable = TRUE;
        st.pInputSurface = inView.Get();
        HRESULT bhr = vctx->VideoProcessorBlt(vp.Get(), outView.Get(), 0, 1, &st);
        if (FAILED(bhr)) return false;
        ctx->CopyResource(stagingTex.Get(), nv12Tex.Get());

        D3D11_MAPPED_SUBRESOURCE map = {};
        if (FAILED(ctx->Map(stagingTex.Get(), 0, D3D11_MAP_READ, 0, &map))) return false;
        const uint8_t* ySrc = (const uint8_t*)map.pData;
        const uint8_t* uvSrc = ySrc + (size_t)map.RowPitch * outH;
        for (int y = 0; y < outH; y++) memcpy(out.data() + (size_t)y * outW, ySrc + (size_t)y * map.RowPitch, outW);
        uint8_t* uvDst = out.data() + (size_t)outW * outH;
        for (int y = 0; y < outH / 2; y++) memcpy(uvDst + (size_t)y * outW, uvSrc + (size_t)y * map.RowPitch, outW);
        ctx->Unmap(stagingTex.Get(), 0);

        if (cursorVisible && cursor.valid) drawCursor(out, outCursor, cursorPos);
        return true;
    }

    static inline uint8_t clamp8(int v) { return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v); }

    void drawCursor(std::vector<uint8_t>& buf, CursorShape& cs, POINT pos) {
        if (cs.width == 0 || cs.height == 0 || cs.data.empty()) return;
        // 指针位置换算到输出画面坐标（扣除虚拟桌面偏移并缩放）
        double sx = (double)outW / (double)srcW, sy = (double)outH / (double)srcH;
        int px = (int)llround((pos.x - desktopRect.left) * sx) - (int)llround(cs.hotX * sx);
        int py = (int)llround((pos.y - desktopRect.top) * sy) - (int)llround(cs.hotY * sy);
        int cw = (int)llround(cs.width * sx), ch = (int)llround(cs.height * sy);
        if (cw <= 0 || ch <= 0 || cw > 512 || ch > 512) return;
        int srcH = cs.height;
        if (cs.type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME) srcH = cs.height / 2;
        for (int y = 0; y < ch; y++) {
            int dy = py + y;
            if (dy < 0 || dy >= outH) continue;
            int syi = y * srcH / ch;
            for (int x = 0; x < cw; x++) {
                int dx = px + x;
                if (dx < 0 || dx >= outW) continue;
                int sxi = x * (int)cs.width / cw;
                uint8_t r = 0, g = 0, b = 0, a = 255;
                if (cs.type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_COLOR || cs.type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MASKED_COLOR) {
                    size_t off = (size_t)syi * cs.pitch + (size_t)sxi * 4;
                    if (off + 3 >= cs.data.size()) continue;
                    b = cs.data[off]; g = cs.data[off + 1]; r = cs.data[off + 2]; a = cs.data[off + 3];
                    if (cs.type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MASKED_COLOR && a == 255) {
                        // MASKED_COLOR: alpha 0x00 表示正常 XOR，这里直接把非 0 alpha 当不透明处理
                        a = 255;
                    }
                    if (a == 0) continue;
                } else if (cs.type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME) {
                    int byteOff = (size_t)syi * cs.pitch + (sxi >> 3);
                    if (byteOff >= (int)cs.data.size()) continue;
                    int bit = 7 - (sxi & 7);
                    bool andBit = (cs.data[byteOff] >> bit) & 1;
                    int xorOff = (size_t)(syi + srcH) * cs.pitch + (sxi >> 3);
                    if (xorOff >= (int)cs.data.size()) continue;
                    bool xorBit = (cs.data[xorOff] >> bit) & 1;
                    if (andBit && !xorBit) continue;      // 透明
                    if (andBit && xorBit) {               // 反色
                        uint8_t* yp = buf.data() + (size_t)dy * outW + dx;
                        *yp = (uint8_t)(235 - *yp + 16);
                        continue;
                    }
                    r = g = b = xorBit ? 255 : 0; a = 255;
                } else continue;
                // 转 BT.709 limited YUV 并与目标像素做 alpha 混合
                double fr = r, fg = g, fb = b;
                double Y = (0.2126 * fr + 0.7152 * fg + 0.0722 * fb) / 255.0;
                double Cb = (fb / 255.0 - Y) / 1.8556;
                double Cr = (fr / 255.0 - Y) / 1.5748;
                int cy = (int)llround(16 + 219 * Y), cbc = (int)llround(128 + 224 * Cb), crc = (int)llround(128 + 224 * Cr);
                double al = a / 255.0;
                uint8_t* yp = buf.data() + (size_t)dy * outW + dx;
                int ny = (int)llround(*yp * (1 - al) + cy * al);
                *yp = clamp8(ny);
                if ((dx & 1) == 0 && (dy & 1) == 0) {
                    size_t uoff = (size_t)outW * outH + (size_t)(dy / 2) * outW + (dx & ~1);
                    if (uoff + 1 < buf.size()) {
                        int nb = (int)llround(buf[uoff] * (1 - al) + cbc * al);
                        int nr = (int)llround(buf[uoff + 1] * (1 - al) + crc * al);
                        buf[uoff] = clamp8(nb); buf[uoff + 1] = clamp8(nr);
                    }
                }
            }
        }
    }
};

// ---------------------------------------------------------------- H.264 MFT encoder
static std::vector<uint8_t> buildAvcCFromAnnexB(const uint8_t* data, size_t len) {
    const uint8_t* sps = nullptr; size_t spsLen = 0;
    const uint8_t* pps = nullptr; size_t ppsLen = 0;
    size_t i = 0;
    auto findStart = [&](size_t from, size_t& scLen) -> size_t {
        for (size_t k = from; k + 3 < len; k++) {
            if (data[k] == 0 && data[k + 1] == 0) {
                if (data[k + 2] == 1) { scLen = 3; return k; }
                if (k + 3 < len && data[k + 2] == 0 && data[k + 3] == 1) { scLen = 4; return k; }
            }
        }
        return len;
    };
    while (i < len) {
        size_t sc = 0; size_t p = findStart(i, sc);
        if (p >= len) break;
        size_t ns = p + sc;
        size_t sc2 = 0; size_t ne = findStart(ns, sc2);
        size_t nlen = (ne < len ? ne : len) - ns;
        if (nlen > 0) {
            uint8_t t = data[ns] & 0x1F;
            if (t == 7 && !sps) { sps = data + ns; spsLen = nlen; }
            else if (t == 8 && !pps) { pps = data + ns; ppsLen = nlen; }
        }
        i = ne;
    }
    if (!sps || !pps || spsLen < 4 || spsLen > 65535 || ppsLen > 65535) return {};
    std::vector<uint8_t> c;
    c.push_back(1); c.push_back(sps[1]); c.push_back(sps[2]); c.push_back(sps[3]);
    c.push_back(0xFF);  // lengthSizeMinusOne = 3
    c.push_back(0xE1);  // numOfSequenceParameterSets = 1
    c.push_back((uint8_t)(spsLen >> 8)); c.push_back((uint8_t)(spsLen & 0xFF));
    c.insert(c.end(), sps, sps + spsLen);
    c.push_back(1);
    c.push_back((uint8_t)(ppsLen >> 8)); c.push_back((uint8_t)(ppsLen & 0xFF));
    c.insert(c.end(), pps, pps + ppsLen);
    return c;
}

struct NalRange { size_t start; size_t scLen; size_t len; };

static void scanAnnexBNals(const uint8_t* d, size_t n, std::vector<NalRange>& out) {
    out.clear();
    size_t i = 0;
    bool in = false; size_t start = 0, scLen = 0;
    while (i + 2 < n) {
        if (d[i] == 0 && d[i + 1] == 0 && (d[i + 2] == 1 || (i + 3 < n && d[i + 2] == 0 && d[i + 3] == 1))) {
            size_t curSc = d[i + 2] == 1 ? 3 : 4;
            if (in && i > start) out.push_back({ start, scLen, i - start });
            start = i + curSc; scLen = curSc; in = true;
            i = start;
        } else {
            i++;
        }
    }
    if (in && start < n) out.push_back({ start, scLen, n - start });
}

static bool isKeyframeAnnexB(const uint8_t* d, size_t n, bool hevc = false) {
    std::vector<NalRange> nals;
    scanAnnexBNals(d, n, nals);
    for (const auto& r : nals) {
        if (r.len == 0 || r.start >= n) continue;
        if (hevc) {
            int t = (d[r.start] >> 1) & 0x3F;
            if (t >= 16 && t <= 21) return true;   // BLA / IDR / CRA
        } else {
            if ((d[r.start] & 0x1F) == 5) return true;
        }
    }
    return false;
}

struct Encoder {
    ComPtr<IMFTransform> mft;
    ComPtr<IMFMediaEventGenerator> evgen;
    ComPtr<ICodecAPI> codec;
    int w = 0, h = 0, fps = 0;
    bool hdrMode = false;
    bool async = false;
    bool providesSamples = false;
    uint64_t frameIdx = 0;
    uint64_t startTick = 0;
    std::vector<uint8_t> avcC;
    std::vector<uint8_t> h265Params;   // 缓存的 HEVC VPS/SPS/PPS（Annex-B，带起始码），关键帧缺失时补齐
    bool cfgSent = false;
    uint64_t lastOutTick = 0;
    uint64_t outCount = 0;
    bool forceKey = true;

    void reset() {
        mft.Reset(); evgen.Reset(); codec.Reset();
        w = h = fps = 0; hdrMode = false; async = false; providesSamples = false;
        frameIdx = 0; startTick = 0; avcC.clear(); h265Params.clear(); cfgSent = false; lastOutTick = 0; outCount = 0; forceKey = true;
    }

    bool init(int W, int H, int FPS, int bitrateMbps, bool hdr) {
        w = W; h = H; fps = FPS; hdrMode = hdr;
        int br = bitrateMbps * 1000000;
        MFT_REGISTER_TYPE_INFO outT = { MFMediaType_Video, hdrMode ? MFVideoFormat_HEVC : MFVideoFormat_H264 };
        MFT_REGISTER_TYPE_INFO inT = { MFMediaType_Video, hdrMode ? MFVideoFormat_P010 : MFVideoFormat_NV12 };
        IMFActivate** acts = nullptr; UINT32 count = 0;
        MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER, &inT, &outT, &acts, &count);
        Log("found %u hardware %s encoder(s)", count, hdrMode ? "HEVC Main10" : "H264");
        HRESULT hr = E_FAIL;
        for (UINT32 i = 0; i < count && !mft; i++) {
            WCHAR* name = nullptr; UINT32 cch = 0;
            acts[i]->GetAllocatedString(MFT_FRIENDLY_NAME_Attribute, &name, &cch);
            ComPtr<IMFTransform> cand;
            HRESULT ahr = acts[i]->ActivateObject(IID_PPV_ARGS(&cand));
            if (SUCCEEDED(ahr) && cand) {
                if (configure(cand.Get(), br)) {
                    mft = cand;
                    Log("using hardware encoder: %ls", name ? name : L"?");
                } else {
                    Log("hardware encoder %ls rejected config (hr=%08X)", name ? name : L"?", hr);
                }
            } else {
                Log("activate %ls failed hr=%08X", name ? name : L"?", ahr);
            }
            if (name) CoTaskMemFree(name);
        }
        if (acts) { for (UINT32 i = 0; i < count; i++) acts[i]->Release(); CoTaskMemFree(acts); }
        if (!mft) {
            if (hdrMode) {
                Log("no usable hardware HEVC Main10 encoder");
                return false;
            }
            Log("no usable hardware encoder, falling back to software H264 Encoder MFT");
            ComPtr<IMFTransform> sw;
            hr = CoCreateInstance(CLSID_CMSH264EncoderMFT, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&sw));
            if (FAILED(hr) || !configure(sw.Get(), br)) { Log("software encoder configure failed hr=%08X", hr); return false; }
            mft = sw;
        }
        hr = mft->QueryInterface(IID_PPV_ARGS(&evgen));
        hr = mft->QueryInterface(IID_PPV_ARGS(&codec));
        mft->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
        mft->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
        startTick = GetTickCount64();
        lastOutTick = startTick;
        return true;
    }

    bool configure(IMFTransform* cand, int br) {
        IMFAttributes* attr = nullptr;
        if (SUCCEEDED(cand->GetAttributes(&attr)) && attr) {
            UINT32 isAsync = 0; attr->GetUINT32(MF_TRANSFORM_ASYNC, &isAsync);
            if (isAsync) { attr->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE); async = true; }
            else async = false;
            attr->Release();
        }
        IMFMediaType* ot = nullptr; MFCreateMediaType(&ot);
        ot->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        ot->SetGUID(MF_MT_SUBTYPE, hdrMode ? MFVideoFormat_HEVC : MFVideoFormat_H264);
        MFSetAttributeSize(ot, MF_MT_FRAME_SIZE, w, h);
        MFSetAttributeRatio(ot, MF_MT_FRAME_RATE, fps, 1);
        MFSetAttributeRatio(ot, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
        ot->SetUINT32(MF_MT_AVG_BITRATE, br);
        ot->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        if (hdrMode) {
            ot->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH265VProfile_Main_420_10);
            ot->SetUINT32(MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT2020);
            ot->SetUINT32(MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_2084);
            ot->SetUINT32(MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT2020_10);
            ot->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
        } else {
            ot->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_High);
        }
        HRESULT hr = cand->SetOutputType(0, ot, 0);
        ot->Release();
        if (FAILED(hr)) { Log("SetOutputType failed hr=%08X", hr); return false; }

        IMFMediaType* it = nullptr; MFCreateMediaType(&it);
        it->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        it->SetGUID(MF_MT_SUBTYPE, hdrMode ? MFVideoFormat_P010 : MFVideoFormat_NV12);
        MFSetAttributeSize(it, MF_MT_FRAME_SIZE, w, h);
        MFSetAttributeRatio(it, MF_MT_FRAME_RATE, fps, 1);
        MFSetAttributeRatio(it, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
        it->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        if (!hdrMode) it->SetUINT32(MF_MT_DEFAULT_STRIDE, (UINT32)w);
        hr = cand->SetInputType(0, it, 0);
        it->Release();
        if (FAILED(hr)) { Log("SetInputType failed hr=%08X", hr); return false; }

        ICodecAPI* cap = nullptr;
        if (SUCCEEDED(cand->QueryInterface(IID_PPV_ARGS(&cap))) && cap) {
            VARIANT v; VariantInit(&v);
            v.vt = VT_UI4; v.ulVal = (ULONG)(fps * 2);
            cap->SetValue(&CODECAPI_AVEncMPVGOPSize, &v);
            v.vt = VT_BOOL; v.boolVal = VARIANT_TRUE;
            cap->SetValue(&CODECAPI_AVLowLatencyMode, &v);
            cap->SetValue(&CODECAPI_AVEncCommonRealTime, &v);  // 部分硬件不支持，忽略失败
            v.vt = VT_UI4; v.ulVal = eAVEncCommonRateControlMode_CBR;
            cap->SetValue(&CODECAPI_AVEncCommonRateControlMode, &v);
            v.ulVal = (ULONG)br;
            cap->SetValue(&CODECAPI_AVEncCommonMeanBitRate, &v);
            v.ulVal = (ULONG)br;
            cap->SetValue(&CODECAPI_AVEncCommonMaxBitRate, &v);
            v.vt = VT_UI4; v.ulVal = 1;   // 无 B 帧，降低延迟
            cap->SetValue(&CODECAPI_AVEncMPVDefaultBPictureCount, &v);
            v.vt = VT_UI4; v.ulVal = 0;
            cap->SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &v);
            cap->Release();
        }
        MFT_OUTPUT_STREAM_INFO si = {};
        if (SUCCEEDED(cand->GetOutputStreamInfo(0, &si))) providesSamples = (si.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0;
        return true;
    }

    void requestKey() {
        if (codec) {
            VARIANT v; VariantInit(&v); v.vt = VT_UI4; v.ulVal = 1;
            codec->SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &v);
        }
        forceKey = true;
    }

    void extractAvcC(const uint8_t* frameData, size_t frameLen) {
        if (!avcC.empty()) return;
        ComPtr<IMFMediaType> cur;
        if (SUCCEEDED(mft->GetOutputCurrentType(0, &cur)) && cur) {
            UINT32 sz = 0;
            if (SUCCEEDED(cur->GetBlobSize(MF_MT_MPEG_SEQUENCE_HEADER, &sz)) && sz > 6 && sz < 4096) {
                std::vector<uint8_t> blob(sz);
                if (SUCCEEDED(cur->GetBlob(MF_MT_MPEG_SEQUENCE_HEADER, blob.data(), sz, &sz))) {
                    if (blob[0] == 1) { avcC.assign(blob.begin(), blob.begin() + sz); Log("avcC from sequence header: %u bytes", sz); }
                }
            }
        }
        if (avcC.empty()) {
            avcC = buildAvcCFromAnnexB(frameData, frameLen);
            Log("avcC built from SPS/PPS: %zu bytes", avcC.size());
        }
    }

    bool hasHevcNal(const uint8_t* d, size_t l, int type) {
        std::vector<NalRange> nals;
        scanAnnexBNals(d, l, nals);
        for (const auto& r : nals) {
            if (r.start < l && r.len > 0) {
                int t = (d[r.start] >> 1) & 0x3F;
                if (t == type) return true;
            }
        }
        return false;
    }

    // 从关键帧中缓存 VPS(32)/SPS(33)/PPS(34)，带 4 字节起始码；后续关键帧若缺少参数集则前置补齐
    void cacheHevcParams(const uint8_t* d, size_t l) {
        std::vector<NalRange> nals;
        scanAnnexBNals(d, l, nals);
        const NalRange* vps = nullptr; const NalRange* sps = nullptr; const NalRange* pps = nullptr;
        for (const auto& r : nals) {
            if (r.start >= l || r.len == 0) continue;
            int t = (d[r.start] >> 1) & 0x3F;
            if (t == 32 && !vps) vps = &r;
            else if (t == 33 && !sps) sps = &r;
            else if (t == 34 && !pps) pps = &r;
        }
        if (!vps || !sps || !pps) return;
        h265Params.clear();
        const NalRange* order[3] = { vps, sps, pps };
        for (int i = 0; i < 3; i++) {
            static const uint8_t sc[4] = { 0, 0, 0, 1 };
            h265Params.insert(h265Params.end(), sc, sc + 4);
            h265Params.insert(h265Params.end(), d + order[i]->start, d + order[i]->start + order[i]->len);
        }
        Log("HEVC params cached: VPS %zuB SPS %zuB PPS %zuB", vps->len, sps->len, pps->len);
    }

    void sendConfig() {
        if (cfgSent) return;
        if (hdrMode) {
            // HDR：DCC1 16B，codec=1 (HEVC Main10)，flags=1 (HDR10/PQ)，payload 为空；参数集随关键帧 Annex-B 发送
            uint8_t msg[16] = {};
            memcpy(msg, "DCC1", 4);
            put16(msg + 4, (uint16_t)w); put16(msg + 6, (uint16_t)h); put16(msg + 8, (uint16_t)fps);
            msg[10] = 1; msg[11] = 1;
            put32(msg + 12, 0);
            if (tcpSendAll(msg, 16) == 0) {
                cfgSent = true;
                Log("DCC1 sent: %dx%d@%d HEVC Main10 HDR10/PQ (10-bit, params in keyframe)", w, h, fps);
            }
            return;
        }
        if (avcC.empty()) return;
        std::vector<uint8_t> msg(16 + avcC.size());
        memcpy(msg.data(), "DCC1", 4);
        put16(msg.data() + 4, (uint16_t)w); put16(msg.data() + 6, (uint16_t)h); put16(msg.data() + 8, (uint16_t)fps); put16(msg.data() + 10, 0);
        put32(msg.data() + 12, (uint32_t)avcC.size());
        memcpy(msg.data() + 16, avcC.data(), avcC.size());
        if (tcpSendAll(msg.data(), msg.size()) == 0) {
            cfgSent = true;
            Log("DCC1 sent: %dx%d@%d avcC=%zu", w, h, fps, avcC.size());
        }
    }

    void pushFrame(const uint8_t* annexB, size_t len, bool key) {
        std::vector<uint8_t> dcf(24 + len);
        uint32_t seq = gSeq.fetch_add(1);
        uint64_t ptsUs = (GetTickCount64() - startTick) * 1000ULL;
        memcpy(dcf.data(), "DCF1", 4);
        put32(dcf.data() + 4, seq);
        put64(dcf.data() + 8, ptsUs);
        dcf[16] = key ? 1 : 0; dcf[17] = dcf[18] = dcf[19] = 0;
        put32(dcf.data() + 20, (uint32_t)len);
        memcpy(dcf.data() + 24, annexB, len);
        SendFrame f;
        f.len = (uint32_t)dcf.size();
        f.key = key;
        f.enqTick = GetTickCount64();
        f.data = (uint8_t*)malloc(f.len);
        if (!f.data) return;
        memcpy(f.data, dcf.data(), f.len);
        enqueueFrame(f);
        outCount++;
    }

    bool handleOutputSample(IMFSample* outSample) {
        DWORD total = 0;
        if (!outSample) return false;
        outSample->GetTotalLength(&total);
        if (total == 0) return false;
        IMFMediaBuffer* cb = nullptr;
        if (FAILED(outSample->ConvertToContiguousBuffer(&cb)) || !cb) return false;
        bool done = false;
        BYTE* d = nullptr; DWORD l = 0;
        if (SUCCEEDED(cb->Lock(&d, nullptr, &l)) && l > 0) {
            if (hdrMode) {
                sendConfig();
                bool key = isKeyframeAnnexB(d, l, true);
                bool hasAll = hasHevcNal(d, l, 32) && hasHevcNal(d, l, 33) && hasHevcNal(d, l, 34);
                if (hasAll) cacheHevcParams(d, l);
                if (cfgSent) {
                    if (key && !hasAll && !h265Params.empty()) {
                        std::vector<uint8_t> tmp;
                        tmp.reserve(h265Params.size() + l);
                        tmp.insert(tmp.end(), h265Params.begin(), h265Params.end());
                        tmp.insert(tmp.end(), d, d + l);
                        pushFrame(tmp.data(), tmp.size(), key);
                    } else {
                        pushFrame(d, l, key);
                    }
                    done = true;
                }
            } else {
                extractAvcC(d, l);
                sendConfig();
                bool key = isKeyframeAnnexB(d, l, false);
                if (cfgSent) { pushFrame(d, l, key); done = true; }
            }
            cb->Unlock();
        }
        cb->Release();
        return done;
    }

    // 调用一次 ProcessOutput：返回 1=取到输出，0=需要更多输入，-1=其他错误
    int drainOnce() {
        if (evgen) {
            for (int e = 0; e < 16; e++) {
                IMFMediaEvent* ev = nullptr;
                HRESULT eh = evgen->GetEvent(MF_EVENT_FLAG_NO_WAIT, &ev);
                if (FAILED(eh)) break;
                if (ev) ev->Release();
            }
        }
        IMFMediaBuffer* ob = nullptr;
        IMFSample* os = nullptr;
        MFCreateSample(&os);
        if (!providesSamples) {
            MFCreateMemoryBuffer(8 * 1024 * 1024, &ob);
            os->AddBuffer(ob);
        }
        MFT_OUTPUT_DATA_BUFFER od = {};
        od.dwStreamID = 0;
        od.pSample = providesSamples ? nullptr : os;
        DWORD status = 0;
        HRESULT hr = mft->ProcessOutput(0, 1, &od, &status);
        int result = -1;
        if (hr == S_OK) {
            IMFSample* outSample = od.pSample ? od.pSample : os;
            result = handleOutputSample(outSample) ? 1 : 0;
        } else if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) {
            result = 0;
        } else {
            static std::atomic<int> warnCount{ 0 };
            if (warnCount.fetch_add(1) < 3) Log("ProcessOutput hr=%08X status=%lu", (unsigned)hr, (unsigned long)status);
            result = -1;
        }
        if (od.pSample && od.pSample != os) od.pSample->Release();
        if (od.pEvents) od.pEvents->Release();
        if (os) os->Release();
        if (ob) ob->Release();
        return result;
    }

    bool encode(const std::vector<uint8_t>& frameData, bool forceKeyNow) {
        size_t dataSize = frameData.size();
        // 构造输入 MediaBuffer + Sample
        IMFMediaBuffer* mb = nullptr;
        if (FAILED(MFCreateMemoryBuffer((DWORD)dataSize, &mb))) return false;
        BYTE* ptr = nullptr;
        if (FAILED(mb->Lock(&ptr, nullptr, nullptr))) { mb->Release(); return false; }
        memcpy(ptr, frameData.data(), dataSize);
        mb->Unlock();
        IMFSample* smp = nullptr;
        MFCreateSample(&smp);
        smp->AddBuffer(mb);
        smp->SetSampleTime((LONGLONG)(frameIdx * (10000000LL / (fps > 0 ? fps : 60))));
        smp->SetSampleDuration(10000000LL / (fps > 0 ? fps : 60));
        frameIdx++;
        if (forceKeyNow || gNeedKey.exchange(0)) {
            requestKey();
        }
        bool gotAny = false;
        HRESULT hr = E_FAIL;
        for (int attempt = 0; attempt < 4 && !gQuit.load(); attempt++) {
            hr = mft->ProcessInput(0, smp, 0);
            if (hr != MF_E_NOTACCEPTING) break;
            // 异步硬件 MFT 的内部输入队列已满：先轮询取出待输出帧（HEVC MFT 常见 1 帧流水延迟），再重试送入
            uint64_t t0 = GetTickCount64();
            bool gotOne = false;
            while (GetTickCount64() - t0 < 30) {
                int r = drainOnce();
                if (r == 1) { gotOne = true; gotAny = true; }
                else if (r < 0) break;
                if (r == 0) {
                    if (gotOne) break;
                    Sleep(1);
                }
            }
        }
        if (hr == S_OK) {
            // 快速轮询一次输出：H264 通常同步可取；HEVC 可能需要等下一帧输入后才输出
            for (int k = 0; k < 4 && !gQuit.load(); k++) {
                int r = drainOnce();
                if (r == 1) { gotAny = true; continue; }
                if (r == 0) break;
                break;
            }
        } else if (hr != MF_E_NOTACCEPTING) {
            Log("ProcessInput failed hr=%08X", hr);
        }
        smp->Release(); mb->Release();
        gEncFrames++;
        return gotAny;
    }
};

// ---------------------------------------------------------------- main
static Encoder gEnc;
static Capture gCap;

int main(int argc, char** argv) {
    SetConsoleOutputCP(CP_UTF8);
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    timeBeginPeriod(1);
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--host") && i + 1 < argc) gHost = argv[++i];
        else if (!strcmp(argv[i], "--bind-ip") && i + 1 < argc) gBindIp = argv[++i];
        else if (!strcmp(argv[i], "--port") && i + 1 < argc) gPort = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--fps") && i + 1 < argc) gFps = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--bitrate") && i + 1 < argc) gBitrateMbps = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--monitor") && i + 1 < argc) gMonitor = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--hdr")) gHdr = 1;
        else if (!strcmp(argv[i], "--res") && i + 1 < argc) {
            int w = 0, h = 0;
            if (sscanf(argv[++i], "%dx%d", &w, &h) == 2) { gReqW = w; gReqH = h; }
        } else if (!strcmp(argv[i], "--log") && i + 1 < argc) {
            gLogFile = fopen(argv[++i], "w");
        }
    }
    if (gFps < 15) gFps = 60; if (gFps > 144) gFps = 144;
    if (gBitrateMbps < 5) gBitrateMbps = 40;
    Log("DuoCast Windows Sender starting: host=%s bind-ip=%s port=%d fps=%d bitrate=%dMbps monitor=%d res=%dx%d hdr=%d",
        gHost.c_str(), gBindIp.empty() ? "(auto)" : gBindIp.c_str(), gPort, gFps, gBitrateMbps, gMonitor, gReqW, gReqH, gHdr);

    WSADATA wsa; WSAStartup(MAKEWORD(2, 2), &wsa);
    CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    MFStartup(MF_VERSION, 0);

    bool capOk = gCap.init(gMonitor, gReqW, gReqH, gHdr != 0);
    if (!capOk && gHdr) {
        Log("[!] HDR 采集初始化失败，自动回退 SDR H.264");
        gHdr = 0;
        gCap.resetAll();
        capOk = gCap.init(gMonitor, gReqW, gReqH, false);
    }
    if (!capOk) { Log("capture init failed"); return 1; }
    bool encOk = gEnc.init(gCap.outW, gCap.outH, gFps, gBitrateMbps, gHdr != 0);
    if (!encOk && gHdr) {
        Log("[!] HEVC Main10 硬件编码器不可用，自动回退 SDR H.264");
        gHdr = 0;
        gEnc.reset();
        gCap.resetAll();
        if (!gCap.init(gMonitor, gReqW, gReqH, false)) { Log("capture init (SDR fallback) failed"); return 1; }
        encOk = gEnc.init(gCap.outW, gCap.outH, gFps, gBitrateMbps, false);
    }
    if (!encOk) { Log("encoder init failed"); return 1; }
    Log("[+] 编码器就绪: %s %dx%d@%d %d Mbps", gHdr ? "HEVC Main10 HDR10 (BT.2020/PQ) 10-bit" : "H.264 SDR 8-bit", gCap.outW, gCap.outH, gFps, gBitrateMbps);
    if (!setupTransport(gHost.c_str())) { Log("transport setup failed"); return 1; }
    std::thread(tcpDrainThread).detach();
    std::thread(netWriterThread).detach();

    gStartTick = GetTickCount64();
    uint64_t lastStatus = gStartTick, lastFrames = 0, lastBytes = 0;
    uint64_t frameInterval = 1000 / (uint64_t)gFps;
    uint64_t nextFrameTick = gStartTick;
    CursorShape curShape; bool curVisible = false; POINT curPos = {};
    std::vector<uint8_t> frameBuf(gCap.frameBytes());
    bool haveFrame = false;

    while (!gQuit.load()) {
        uint64_t now = GetTickCount64();
        if (now < nextFrameTick) {
            DWORD wait = (DWORD)std::min<uint64_t>(nextFrameTick - now, 4);
            if (wait > 0) Sleep(wait);
            continue;
        }
        // 采集新桌面帧（非阻塞）；桌面静止时沿用上一帧，保证按目标帧率持续出帧
        CursorShape newShape = curShape;
        if (gCap.grab(frameBuf, newShape, curVisible, curPos)) {
            curShape = newShape;
            gCapFrames++;
            haveFrame = true;
        }
        if (!haveFrame) { nextFrameTick = now + 1; continue; }
        nextFrameTick += frameInterval;
        if (nextFrameTick + 2 * frameInterval < now) nextFrameTick = now + frameInterval;

        // 编码（用最近一帧画面；静止画面也能持续输出低码率 P 帧，保持低延迟链路）
        gEnc.encode(frameBuf, false);
        now = GetTickCount64();
        if (now - lastStatus >= 1000) {
            uint64_t cap = gCapFrames, enc = gEncFrames, bytes = gBytesSent;
            Log("stat: cap=%llu enc=%llu fps=%llu mbps=%.1f drops=%llu retx=%llu nack=%llu keyreq=%llu queue=%zu | %s",
                (unsigned long long)cap, (unsigned long long)enc,
                (unsigned long long)(enc - lastFrames), (double)(bytes - lastBytes) * 8.0 / 1e6,
                (unsigned long long)gDrops.load(), (unsigned long long)gRetx.load(), (unsigned long long)gNackReq.load(),
                (unsigned long long)gKeyReq.load(), (size_t)0, gHdr ? "HDR10" : "SDR");
            lastStatus = now; lastFrames = enc; lastBytes = bytes;
        }
    }
    Log("sender exiting");
    if (gUdp != INVALID_SOCKET) closesocket(gUdp);
    if (gTcp != INVALID_SOCKET) closesocket(gTcp);
    if (gLogFile) fclose(gLogFile);
    WSACleanup();
    MFShutdown(); CoUninitialize();
    timeEndPeriod(1);
    return 0;
}
