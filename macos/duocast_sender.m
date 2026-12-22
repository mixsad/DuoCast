// duocast_sender.m — DuoCast macOS 发送端
//
// 流程：创建虚拟显示器(默认 2560x1600@120) → ScreenCaptureKit 采集(缩放到 1920x1200@120)
//       → VideoToolbox 低延迟 H.264 硬件编码 → TCP(默认 47777) 推送到 Windows 接收端
//       → 同时把虚拟屏上的鼠标/滚轮/键盘输入转发给 Windows (SendInput)
//
// 编译：
//   clang -O2 -fobjc-arc -framework Foundation -framework CoreGraphics -framework CoreVideo \
//         -framework CoreMedia -framework VideoToolbox -framework ScreenCaptureKit \
//         -framework ApplicationServices -o duocast-sender duocast_sender.m
//
// 用法：
//   ./duocast-sender --host 192.168.3.41            # 默认 1920x1200@120 推流，虚拟屏 2560x1600@120
//   ./duocast-sender --host 192.168.3.41 --res 2560x1600   # 原生分辨率（M1 Pro 编码器只能 ~90fps）
//   ./duocast-sender --host 192.168.3.41 --no-input # 不转发键鼠
//   ./duocast-sender --host 192.168.3.41 --display 3  # 推送已有显示器（不建虚拟屏）

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <objc/message.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <poll.h>
#import <time.h>
#import <unistd.h>
#import <signal.h>
#import <errno.h>
#import <math.h>
#import <stdatomic.h>
#import <pthread.h>
#if defined(__aarch64__)
#import <arm_neon.h>
#elif defined(__x86_64__)
#include <emmintrin.h>
#endif

#pragma mark - Globals

static int gSock = -1;
static int gCanvasW = 2880, gCanvasH = 1800;   // 虚拟显示器像素分辨率（HiDPI 时逻辑 = 一半 → 1440x900）
static int gOutW = 1920, gOutH = 1200;         // 采集/编码分辨率
static int gFps = 120;
static int gBitrateMbps = 40;
static int gKeyIntSec = 5;
static int gNoInput = 0;
static int gHiDPI = 0;                         // 1 = 虚拟屏 HiDPI 2× 渲染（逻辑分辨率 = canvas/2，按 canvas 像素渲染）
static int gHdr = 0;                           // 1 = HDR10：SCK 10-bit BT.2020/PQ 采集 + HEVC Main10 编码（--hdr）
static int gUseExistingDisplay = 0;            // >0 时使用已有 displayID
static const char *gBindIp = NULL;             // --bind-ip：指定出口网卡 IP（有线/雷电桥直连时避免误走 Wi-Fi）
static CGDirectDisplayID gDisplayID = kCGNullDirectDisplay;
static id gVirtualDisplay = nil;               // 必须强引用，否则虚拟屏会被销毁

static VTCompressionSessionRef gSession = NULL;
static SCStream *gStream = nil;
static id gStreamOutput = nil;
static CFMachPortRef gEventTap = NULL;
static CFRunLoopSourceRef gEventTapSrc = NULL;
static atomic_int gCfgSent = 0;
static atomic_int gQuit = 0;
static atomic_int gInside = 0;
static int gDragMask = 0;               // 位0=左键 位1=右键 位2=中键：在虚拟屏内按下后，拖动期间即使指针划出边界也继续转发
static atomic_uint_fast32_t gSeq = 0;

static atomic_uint_fast64_t gCapFrames = 0, gEncFrames = 0, gBytesSent = 0;
static atomic_uint_fast64_t gVtDropped = 0, gVtErrors = 0, gSkipBusy = 0, gDropNet = 0;
static atomic_uint_fast64_t gVtEmpty = 0, gVtNoBB = 0, gVtTiny = 0, gVtZeroOut = 0;
static atomic_uint_fast64_t gDupSkip = 0;   // 画面与上一编码帧完全相同（脏矩形为空）而跳过的采集帧数
static atomic_uint_fast64_t gVtLastLen = 0;
static atomic_int gInFlight = 0;        // 1 = 有一帧正在编码（防止向 VT 并发塞帧导致它内部丢帧/卡死）
static atomic_uint_fast64_t gInFlightSinceNs = 0;
static atomic_int gNeedKey = 0;         // 网络拥塞丢帧后：下一帧强制关键帧，让解码端立刻恢复

#pragma mark - Networking
//
// 发送与编码解耦：VT 回调 / 事件回调只负责把数据包入队，由独立写线程负责 socket 发送。
// 好处：
//   1) Wi-Fi 抖动或 TCP 发送缓冲满时 send() 阻塞不会卡住 VideoToolbox 编码回调（否则帧率会被拖崩）；
//   2) 鼠标/键盘等输入消息优先于视频帧发送，网络挤的时候光标依然跟手；
//   3) 视频队列限长（最多 2 帧）：网络来不及发时丢弃过期帧并强制下一帧关键帧，延迟不会越积越大。

typedef struct OutPkt {
    uint8_t *data;
    size_t len;
    int isKey;
    uint64_t enqNs;
    struct OutPkt *next;
} OutPkt;

static pthread_mutex_t gNetMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gNetCond = PTHREAD_COND_INITIALIZER;
static OutPkt *gFrameHead = NULL, *gFrameTail = NULL;
static int gFrameCount = 0;
static OutPkt *gInHead = NULL, *gInTail = NULL;
static atomic_int gNetStop = 0;
static pthread_t gNetThread;
static int gNetStarted = 0;

// ---- 无线传输（UDP 分片 + NACK 选择性重传 + 码率整形 + 自适应码率 ABR）----
// 为什么不用 TCP 传视频：Wi-Fi 上偶发丢包时 TCP 要等重传超时（macOS 最小 RTO 200ms），并且大发送缓冲会把延迟越积越高。
// 现在视频帧切成 ~1200B 的 UDP 分片（DCV1），丢了哪片由接收端 NACK 指定重发（1 个 RTT ≈ 3–5ms），
// 发送端按 1.35× 码率做令牌桶整形避免关键帧突发灌爆路由缓冲；拥塞时 ABR 自动降码率、丢帧后立刻补关键帧。
#define UDP_CHUNK 1180
#define UDP_MAX_QUEUE_FRAMES 3
#define HIST_SLOTS 128
static int gUdpSock = -1;
static int gUdpMode = 0;                    // 1 = 与接收端协商成功：视频走 UDP（DCV1），TCP 只走 CFG/键鼠
static struct sockaddr_in gUdpPeer;
static pthread_t gUdpThread;
static int gUdpThreadStarted = 0;
static uint8_t *gHistData[HIST_SLOTS];      // 最近若干帧完整缓冲，供 NACK 选择性重传
static uint32_t gHistLen[HIST_SLOTS], gHistSeq[HIST_SLOTS];
static int gHistValid[HIST_SLOTS];
static pthread_mutex_t gHistMutex = PTHREAD_MUTEX_INITIALIZER;
static atomic_int gAbrMbps = 0;             // 自适应码率当前值（Mbps）
static atomic_uint_fast64_t gLagMaxUs = 0;  // 统计周期内 “帧入队→发完” 的最大耗时（us）
static atomic_uint_fast64_t gRetransFrags = 0, gNackReq = 0, gFramesUdp = 0, gUdpSendErr = 0, gKeyReqs = 0;
static int gSimLossPct = 0;                 // 调试：随机丢分片百分比（模拟无线丢包）
static int gSimDropSeq = -1;                // 调试：整帧丢弃指定 seq（测关键帧恢复）

static int sendAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = send(fd, p, len, 0);
        if (n <= 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += n; len -= (size_t)n;
    }
    return 0;
}

// gSock（TCP 控制通道）的所有写入都经这里串行化：键鼠直发线程和写线程（CFG）可能同时写
static pthread_mutex_t gTcpTxMutex = PTHREAD_MUTEX_INITIALIZER;
static int tcpSendAll(const uint8_t *buf, size_t len) {
    pthread_mutex_lock(&gTcpTxMutex);
    int r = sendAll(gSock, buf, len);
    pthread_mutex_unlock(&gTcpTxMutex);
    return r;
}

static void put32(uint8_t *p, uint32_t v) { p[0]=(uint8_t)v; p[1]=(uint8_t)(v>>8); p[2]=(uint8_t)(v>>16); p[3]=(uint8_t)(v>>24); }
static void put16(uint8_t *p, uint16_t v) { p[0]=(uint8_t)v; p[1]=(uint8_t)(v>>8); }
static void put64(uint8_t *p, uint64_t v) { for (int i=0;i<8;i++) p[i]=(uint8_t)(v>>(8*i)); }

// 入队一个控制消息（CFG 等，走优先队列，不会被关键帧清队误删）
static int enqueueRaw(const uint8_t *data, size_t len, int isKey) {
    (void)isKey;
    OutPkt *p = (OutPkt *)calloc(1, sizeof(OutPkt));
    if (!p) return -1;
    p->data = (uint8_t *)malloc(len);
    if (!p->data) { free(p); return -1; }
    memcpy(p->data, data, len);
    p->len = len;
    pthread_mutex_lock(&gNetMutex);
    if (gInTail) gInTail->next = p; else gInHead = p;
    gInTail = p;
    pthread_cond_signal(&gNetCond);
    pthread_mutex_unlock(&gNetMutex);
    return 0;
}

// 入队一帧（24 字节帧头 + Annex-B 负载，一次 malloc、一次拷贝）
static void enqueueFrame(const uint8_t *hdr, const uint8_t *body, size_t bodyLen, int isKey) {
    pthread_mutex_lock(&gNetMutex);
    // 队列积压过多（>6 帧）：说明网络发不动了。丢新帧并让下一帧强制关键帧，延迟不会越积越大。
    if (gFrameCount >= UDP_MAX_QUEUE_FRAMES && !isKey) {
        atomic_store(&gNeedKey, 1);
        atomic_fetch_add(&gDropNet, 1);
        pthread_mutex_unlock(&gNetMutex);
        return;
    }
    // 新的关键帧到来：清掉队列里所有过期的旧帧，直接跳到最新画面
    if (isKey) {
        while (gFrameHead) {
            OutPkt *q = gFrameHead; gFrameHead = q->next;
            free(q->data); free(q); gFrameCount--;
        }
        gFrameTail = NULL;
    }
    OutPkt *p = (OutPkt *)calloc(1, sizeof(OutPkt));
    if (!p) { pthread_mutex_unlock(&gNetMutex); return; }
    p->data = (uint8_t *)malloc(24 + bodyLen);
    if (!p->data) { free(p); pthread_mutex_unlock(&gNetMutex); return; }
    memcpy(p->data, hdr, 24);
    memcpy(p->data + 24, body, bodyLen);
    p->len = 24 + bodyLen; p->isKey = isKey;
    p->enqNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (gFrameTail) gFrameTail->next = p; else gFrameHead = p;
    gFrameTail = p; gFrameCount++;
    pthread_cond_signal(&gNetCond);
    pthread_mutex_unlock(&gNetMutex);
}

// ---- UDP 发送：令牌桶整形 + 分片 ----
// 令牌桶：允许 256KB 瞬时突发（吸收复杂帧的整帧突发），其余按 1.6×码率 + 2MB/s 平滑放出。
// 平滑改成「成组放行」：欠账攒到约 8 个分片（≈9.6KB，空口约 0.1ms）才睡一次，
// 把每秒上万次 send+nanosleep 的系统调用/线程唤醒缩到千次级别，发送线程 CPU 显著下降，
// 同时突发粒度仍远小于 Wi-Fi 驱动的聚合/队列缓冲，不会造成队列堆积或延迟上升。
static double gTbTokens = 262144.0;
static const double kTbBurst = 262144.0;
static uint64_t gTbLastNs = 0;
static const double kTbSleepDebt = -8.0 * (18 + UDP_CHUNK);

static double paceBytesPerSec(void) {
    int mb = atomic_load(&gAbrMbps);
    if (mb <= 0) mb = gBitrateMbps;
    return mb * 1e6 / 8.0 * 1.6 + 2.0e6;    // 约 1.6× 码率 + 2MB/s 余量
}

static void paceConsume(size_t bytes) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!gTbLastNs) gTbLastNs = now;
    double dt = (double)(now - gTbLastNs) / 1e9;
    gTbLastNs = now;
    double rate = paceBytesPerSec();
    gTbTokens += dt * rate;
    if (gTbTokens > kTbBurst) gTbTokens = kTbBurst;
    gTbTokens -= (double)bytes;
    if (gTbTokens < kTbSleepDebt) {
        double waitS = (-gTbTokens) / rate;
        struct timespec ts;
        ts.tv_sec = (time_t)waitS;
        ts.tv_nsec = (long)((waitS - (double)ts.tv_sec) * 1e9);
        if (ts.tv_nsec < 0) ts.tv_nsec = 0;
        nanosleep(&ts, NULL);
        gTbLastNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        gTbTokens = 0;
    }
}

static void putUdpHdr(uint8_t *p, uint32_t seq, uint16_t fragIdx, uint16_t fragCount, uint32_t frameLen, int isKey, int isRetx) {
    memcpy(p, "DCV1", 4);
    p[4] = (uint8_t)((isKey ? 1 : 0) | (isRetx ? 2 : 0));
    p[5] = 0;
    put16(p + 6, fragIdx); put16(p + 8, fragCount);
    put32(p + 10, seq); put32(p + 14, frameLen);
}

// 接管一块已 malloc 的完整帧缓冲（24B 头 + Annex-B），放进历史环供 NACK 重传。
// 直接转移所有权：省掉每帧一次整帧 malloc + memcpy（写线程发完不再 free 这块内存）。
static void histStoreOwn(uint32_t seq, uint8_t *data, uint32_t len) {
    int slot = (int)(seq % HIST_SLOTS);
    pthread_mutex_lock(&gHistMutex);
    free(gHistData[slot]);
    gHistData[slot] = data; gHistLen[slot] = len; gHistSeq[slot] = seq; gHistValid[slot] = 1;
    pthread_mutex_unlock(&gHistMutex);
}

// 把一个 DCF1 帧（24 字节头 + Annex-B）切成分片经 UDP 发出；帧缓冲整块移交历史环供 NACK 重传
static void sendUdpFrame(OutPkt *pkt) {
    const uint8_t *buf = pkt->data;
    uint32_t len = (uint32_t)pkt->len;
    if (len < 24) return;
    uint32_t seq = (uint32_t)buf[4] | ((uint32_t)buf[5] << 8) | ((uint32_t)buf[6] << 16) | ((uint32_t)buf[7] << 24);
    uint16_t fragCount = (uint16_t)((len + UDP_CHUNK - 1) / UDP_CHUNK);
    histStoreOwn(seq, pkt->data, len);
    pkt->data = NULL;   // 所有权已移交历史环，写线程不要再 free
    uint8_t out[18 + UDP_CHUNK];
    // 关键帧给满 256KB 的突发额度（令牌桶有效上限），之后的字节按整形速率放出。
    // 不要把上限再往上抬：更大的瞬时突发会超出 Wi-Fi 驱动聚合队列，导致关键帧丢包后整帧重传/卡顿。
    if (pkt->isKey && gTbTokens < kTbBurst) gTbTokens = kTbBurst;
    int dropAll = (gSimDropSeq >= 0 && (int)seq == gSimDropSeq);
    for (uint16_t i = 0; i < fragCount; i++) {
        size_t off = (size_t)i * UDP_CHUNK;
        size_t n = len - off; if (n > UDP_CHUNK) n = UDP_CHUNK;
        if (dropAll) continue;
        if (gSimLossPct > 0 && (rand() % 100) < gSimLossPct) continue;
        putUdpHdr(out, seq, i, fragCount, len, pkt->isKey, 0);
        memcpy(out + 18, buf + off, n);
        paceConsume(18 + n);
        if (send(gUdpSock, out, 18 + n, 0) < 0) atomic_fetch_add(&gUdpSendErr, 1);
    }
    atomic_fetch_add(&gFramesUdp, 1);
    uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t lagUs = pkt->enqNs ? (nowNs - pkt->enqNs) / 1000 : 0;
    if (lagUs > atomic_load(&gLagMaxUs)) atomic_store(&gLagMaxUs, lagUs);
}

// 接收端回包线程：NACK（'DCN1'：重传指定分片）/ 关键帧请求（'DCK1'）
static void *udpCtrlMain(void *arg) {
    (void)arg;
    uint8_t rbuf[2048];
    while (!atomic_load(&gNetStop)) {
        ssize_t n = recv(gUdpSock, rbuf, sizeof(rbuf), 0);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) continue;
            if (atomic_load(&gNetStop)) break;
            usleep(2000);
            continue;
        }
        if (n >= 12 && !memcmp(rbuf, "DCN1", 4)) {
            uint32_t seq; memcpy(&seq, rbuf + 4, 4);
            uint16_t cnt; memcpy(&cnt, rbuf + 8, 2);
            int wantAll = (cnt == 0xFFFF);        // 接收端整帧一片都没收到：整帧重发
            if (!wantAll && ((size_t)n < 12 + (size_t)cnt * 2 || cnt == 0)) continue;
            atomic_fetch_add(&gNackReq, wantAll ? 1 : cnt);
            // 先在锁内拷出要重传的分片，解锁后再发送：避免拥塞时持锁 send 阻塞编码/入队线程
            size_t cap = wantAll ? (size_t)1024 * (18 + UDP_CHUNK) : (size_t)cnt * (18 + UDP_CHUNK);
            uint8_t *outs = (uint8_t *)malloc(cap);
            size_t used = 0;
            int nout = 0;
            if (outs) {
                pthread_mutex_lock(&gHistMutex);
                int slot = (int)(seq % HIST_SLOTS);
                if (gHistValid[slot] && gHistSeq[slot] == seq && gHistLen[slot] >= 24) {
                    uint32_t len = gHistLen[slot];
                    uint16_t fragCount = (uint16_t)((len + UDP_CHUNK - 1) / UDP_CHUNK);
                    int isKey = (gHistData[slot][16] & 1) != 0;
                    uint16_t nreq = wantAll ? (uint16_t)(fragCount > 1024 ? 1024 : fragCount) : cnt;
                    for (uint16_t k = 0; k < nreq; k++) {
                        uint16_t idx;
                        if (wantAll) idx = k;
                        else memcpy(&idx, rbuf + 12 + k * 2, 2);
                        if (idx >= fragCount) continue;
                        size_t off = (size_t)idx * UDP_CHUNK;
                        size_t m = len - off; if (m > UDP_CHUNK) m = UDP_CHUNK;
                        putUdpHdr(outs + used, seq, idx, fragCount, len, isKey, 1);
                        memcpy(outs + used + 18, gHistData[slot] + off, m);
                        used += 18 + m;
                        nout++;
                    }
                }
                pthread_mutex_unlock(&gHistMutex);
                size_t pos = 0;
                for (int i = 0; i < nout; i++) {
                    uint32_t flen; memcpy(&flen, outs + pos + 14, 4);
                    uint16_t fidx; memcpy(&fidx, outs + pos + 6, 2);
                    size_t off = (size_t)fidx * UDP_CHUNK;
                    size_t m = flen - off; if (m > UDP_CHUNK) m = UDP_CHUNK;
                    if (send(gUdpSock, outs + pos, 18 + m, 0) > 0) atomic_fetch_add(&gRetransFrags, 1);
                    pos += 18 + m;
                }
                free(outs);
            }
        } else if (n >= 4 && !memcmp(rbuf, "DCK1", 4)) {
            // 接收端丢帧了，P 帧链断：下一帧立刻强制关键帧
            atomic_fetch_add(&gKeyReqs, 1);
            atomic_store(&gNeedKey, 1);
        }
    }
    return NULL;
}

static void *netWriterMain(void *arg) {
    (void)arg;
    for (;;) {
        pthread_mutex_lock(&gNetMutex);
        while (!gInHead && !gFrameHead && !atomic_load(&gNetStop))
            pthread_cond_wait(&gNetCond, &gNetMutex);
        if (!gInHead && !gFrameHead && atomic_load(&gNetStop)) { pthread_mutex_unlock(&gNetMutex); break; }
        OutPkt *pkt = NULL;
        int isInput = 0;
        if (gInHead) {                      // 输入/控制消息优先，且不受视频整形限速影响
            pkt = gInHead; gInHead = pkt->next;
            if (!gInHead) gInTail = NULL;
            isInput = 1;
        } else {
            pkt = gFrameHead; gFrameHead = pkt->next;
            if (!gFrameHead) gFrameTail = NULL;
            gFrameCount--;
        }
        pthread_mutex_unlock(&gNetMutex);
        int r = 0;
        if (!isInput && gUdpMode && gUdpSock >= 0) {
            sendUdpFrame(pkt);
            atomic_fetch_add(&gBytesSent, pkt->len);
        } else {
            r = tcpSendAll(pkt->data, pkt->len);
            if (r == 0) atomic_fetch_add(&gBytesSent, pkt->len);
        }
        free(pkt->data); free(pkt);
        if (r != 0) {
            atomic_store(&gQuit, 1);
            break;
        }
    }
    return NULL;
}

static void startNetWriter(void) {
    if (gNetStarted) return;
    pthread_create(&gNetThread, NULL, netWriterMain, NULL);
    gNetStarted = 1;
}

// 与接收端协商 UDP 视频通道：新接收端 accept 后立刻发 "DCU1" + u16 端口；旧接收端不发 → 回退 TCP 视频
// 把 socket 绑定到指定本机网卡 IP，确保双网卡机器走有线/指定链路
static int bindLocalIPv4(int fd) {
    if (!gBindIp || !gBindIp[0]) return 0;
    struct sockaddr_in la;
    memset(&la, 0, sizeof(la));
    la.sin_family = AF_INET;
    la.sin_port = 0;
    if (inet_pton(AF_INET, gBindIp, &la.sin_addr) != 1) {
        fprintf(stderr, "[!] --bind-ip 不是合法 IPv4: %s\n", gBindIp);
        return -1;
    }
    if (bind(fd, (struct sockaddr *)&la, sizeof(la)) != 0) {
        fprintf(stderr, "[!] 绑定本地网卡 %s 失败: %s\n", gBindIp, strerror(errno));
        return -1;
    }
    return 0;
}

static void trySetupUdp(int tcpFd, const struct sockaddr_in *sa) {
    struct pollfd pfd; memset(&pfd, 0, sizeof(pfd));
    pfd.fd = tcpFd; pfd.events = POLLIN;
    uint8_t hello[32]; ssize_t got = 0;
    for (int tries = 0; tries < 40 && got < 6; tries++) {
        int pr = poll(&pfd, 1, 10);
        if (pr > 0 && (pfd.revents & POLLIN)) {
            ssize_t r = recv(tcpFd, hello + got, sizeof(hello) - (size_t)got, MSG_DONTWAIT);
            if (r > 0) { got += r; if (got >= 6) break; continue; }
            if (r == 0) break;
            if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) continue;
            break;
        }
    }
    if (got < 6 || memcmp(hello, "DCU1", 4) != 0) {
        // TCP 握手超时（接收端主循环可能还没来得及 accept）：改用 UDP 探测再问一次
        int probe = socket(AF_INET, SOCK_DGRAM, 0);
        if (probe >= 0) {
            if (bindLocalIPv4(probe) == 0) {
                struct timeval ptv = { 0, 50000 };
                setsockopt(probe, SOL_SOCKET, SO_RCVTIMEO, &ptv, sizeof(ptv));
                uint8_t q[4] = { 'D', 'C', 'Q', '1' }, a[16];
                for (int i = 0; i < 15 && got < 6; i++) {
                    sendto(probe, q, 4, 0, (const struct sockaddr *)sa, sizeof(*sa));
                    ssize_t r = recvfrom(probe, a, sizeof(a), 0, NULL, NULL);
                    if (r >= 6 && memcmp(a, "DCU1", 4) == 0) { memcpy(hello, a, 6); got = 6; break; }
                }
            }
            close(probe);
        }
        if (got < 6) {
            printf("[*] 接收端未协商 UDP（旧版本），视频继续走 TCP\n");
            return;
        }
    }
    int udpPort = hello[4] | (hello[5] << 8);
    int u = socket(AF_INET, SOCK_DGRAM, 0);
    if (u < 0) { perror("udp socket"); return; }
    if (bindLocalIPv4(u) != 0) { close(u); return; }
    struct sockaddr_in ua = *sa;
    ua.sin_port = htons((uint16_t)udpPort);
    if (connect(u, (struct sockaddr *)&ua, sizeof(ua)) != 0) { perror("udp connect"); close(u); return; }
#ifdef SO_NET_SERVICE_TYPE
    // 让 Wi-Fi 把视频包标成 WMM AC_VI（视频队列），在无线竞争/干扰时优先于普通数据
    int svc = NET_SERVICE_TYPE_AV;
    setsockopt(u, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, sizeof(svc));
#endif
    struct timeval tv = { 0, 200000 };
    setsockopt(u, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    int snd = 1024 * 1024;
    setsockopt(u, SOL_SOCKET, SO_SNDBUF, &snd, sizeof(snd));
    gUdpSock = u; gUdpPeer = ua; gUdpMode = 1;
    pthread_create(&gUdpThread, NULL, udpCtrlMain, NULL);
    gUdpThreadStarted = 1;
    printf("[+] 无线传输加速已启用：视频走 UDP 分片 + NACK 选择性重传（端口 %u，Wi-Fi WMM 视频优先级）\n", (unsigned)udpPort);
}

// 输入消息: 'DCI1' | type(1) | rsv(3) | a(u16) | b(u16) | len(u32) | payload —— 入队，由写线程优先发送
static int sendInput(uint8_t type, uint16_t a, uint16_t b, const void *payload, uint32_t len) {
    if (gSock < 0 || gNoInput) return -1;
    if (gUdpMode) {
        // UDP 模式下视频走独立的 UDP 队列，TCP 只剩键鼠/CFG 小包：从事件 tap 线程直接发出，
        // 不排写线程队列 —— 否则写线程给视频分片做 pacing 睡眠时，鼠标事件跟着等，表现为拖动卡、光标漂移。
        uint8_t stackbuf[128];
        size_t tot = 16 + (size_t)len;
        uint8_t *buf = tot <= sizeof(stackbuf) ? stackbuf : (uint8_t *)malloc(tot);
        if (!buf) return -1;
        memcpy(buf, "DCI1", 4);
        buf[4] = type; buf[5] = 0; buf[6] = 0; buf[7] = 0;
        put16(buf + 8, a); put16(buf + 10, b); put32(buf + 12, len);
        if (len > 0) memcpy(buf + 16, payload, len);
        int r = tcpSendAll(buf, tot);
        if (buf != stackbuf) free(buf);
        return r;
    }
    if (!gNetStarted) {                     // 写线程起来之前（启动阶段）直接发
        uint8_t hdr[16];
        memcpy(hdr, "DCI1", 4);
        hdr[4] = type; hdr[5] = 0; hdr[6] = 0; hdr[7] = 0;
        put16(hdr + 8, a); put16(hdr + 10, b); put32(hdr + 12, len);
        int r = sendAll(gSock, hdr, 16);
        if (r == 0 && len > 0) r = sendAll(gSock, payload, len);
        return r;
    }
    size_t tot = 16 + (size_t)len;
    uint8_t stackbuf[64];
    uint8_t *buf = tot <= sizeof(stackbuf) ? stackbuf : (uint8_t *)malloc(tot);
    if (!buf) return -1;
    memcpy(buf, "DCI1", 4);
    buf[4] = type; buf[5] = 0; buf[6] = 0; buf[7] = 0;
    put16(buf + 8, a); put16(buf + 10, b); put32(buf + 12, len);
    if (len > 0) memcpy(buf + 16, payload, len);
    OutPkt *p = (OutPkt *)calloc(1, sizeof(OutPkt));
    if (!p) { if (buf != stackbuf) free(buf); return -1; }
    p->data = (uint8_t *)malloc(tot);
    if (!p->data) { free(p); if (buf != stackbuf) free(buf); return -1; }
    memcpy(p->data, buf, tot);
    if (buf != stackbuf) free(buf);
    p->len = tot;
    pthread_mutex_lock(&gNetMutex);
    if (gInTail) gInTail->next = p; else gInHead = p;
    gInTail = p;
    pthread_cond_signal(&gNetCond);
    pthread_mutex_unlock(&gNetMutex);
    return 0;
}

static int sendConfigMessage(void) {
    // avcC 已在 VT 回调中随关键帧一起发送；这里仅做占位
    return 0;
}

#pragma mark - Virtual display (private CGVirtualDisplay API)

static CGDirectDisplayID createVirtualDisplay(int w, int h, double hz, int hiDPI) {
    Class DescCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class ModeCls = NSClassFromString(@"CGVirtualDisplayMode");
    Class SetCls  = NSClassFromString(@"CGVirtualDisplaySettings");
    Class DispCls = NSClassFromString(@"CGVirtualDisplay");
    if (!DescCls || !ModeCls || !SetCls || !DispCls) {
        fprintf(stderr, "[-] CGVirtualDisplay private API not available on this macOS\n");
        return kCGNullDirectDisplay;
    }

    id desc = ((id(*)(id, SEL))objc_msgSend)((id)DescCls, sel_registerName("alloc"));
    desc = ((id(*)(id, SEL))objc_msgSend)(desc, sel_registerName("init"));
    [desc setValue:@"DuoCast Virtual Display" forKey:@"name"];
    [desc setValue:@(w) forKey:@"maxPixelsWide"];
    [desc setValue:@(h) forKey:@"maxPixelsHigh"];
    [desc setValue:[NSValue valueWithSize:NSMakeSize(w / 7.55, h / 7.55)] forKey:@"sizeInMillimeters"];
    [desc setValue:@(778899) forKey:@"serialNum"];
    [desc setValue:@(0x1111) forKey:@"productID"];
    [desc setValue:@(0x0610) forKey:@"vendorID"];
    [desc setValue:[NSValue valueWithPoint:NSMakePoint(0.68, 0.32)] forKey:@"redPrimary"];
    [desc setValue:[NSValue valueWithPoint:NSMakePoint(0.265, 0.69)] forKey:@"greenPrimary"];
    [desc setValue:[NSValue valueWithPoint:NSMakePoint(0.15, 0.06)] forKey:@"bluePrimary"];
    [desc setValue:[NSValue valueWithPoint:NSMakePoint(0.3127, 0.3290)] forKey:@"whitePoint"];
    [desc setValue:dispatch_get_main_queue() forKey:@"queue"];

    id mode = ((id(*)(id, SEL))objc_msgSend)((id)ModeCls, sel_registerName("alloc"));
    // HiDPI：模式填逻辑分辨率（w/2 × h/2），settings.hiDPI=1 让系统按 2× 像素（w × h）渲染
    unsigned mw = (unsigned)(hiDPI ? w / 2 : w), mh = (unsigned)(hiDPI ? h / 2 : h);
    // 注意 refreshRate 参数类型是 double（传 float/NSInteger 会让刷新率变 0 导致 applySettings 失败）
    mode = ((id(*)(id, SEL, unsigned int, unsigned int, double))objc_msgSend)(mode,
        sel_registerName("initWithWidth:height:refreshRate:"), mw, mh, (double)hz);

    id settings = ((id(*)(id, SEL))objc_msgSend)((id)SetCls, sel_registerName("alloc"));
    settings = ((id(*)(id, SEL))objc_msgSend)(settings, sel_registerName("init"));
    [settings setValue:@(hiDPI ? 1 : 0) forKey:@"hiDPI"];
    [settings setValue:@[mode] forKey:@"modes"];

    id disp = ((id(*)(id, SEL))objc_msgSend)((id)DispCls, sel_registerName("alloc"));
    disp = ((id(*)(id, SEL, id))objc_msgSend)(disp, sel_registerName("initWithDescriptor:"), desc);
    BOOL ok = ((BOOL(*)(id, SEL, id))objc_msgSend)(disp, sel_registerName("applySettings:"), settings);
    if (!ok) {
        fprintf(stderr, "[-] CGVirtualDisplay applySettings failed\n");
        return kCGNullDirectDisplay;
    }
    gVirtualDisplay = disp;
    CGDirectDisplayID did = (CGDirectDisplayID)[[disp valueForKey:@"displayID"] unsignedIntValue];
    return did;
}

static void configureDisplay(CGDirectDisplayID did, int w, int h, double hz, int placeRight, int hiDPI) {
    // 1) 选择精确的模式
    // 注意：HiDPI 模式（逻辑 w/2 × h/2、像素 w × h）默认不出现在 CGDisplayCopyAllDisplayModes 列表里，
    // 必须带 kCGDisplayShowDuplicateLowResolutionModes 选项才会枚举出来。
    CFDictionaryRef opt = NULL;
    if (hiDPI) opt = (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, opt);
    CGDisplayModeRef best = NULL;
    if (modes) {
        CFIndex n = CFArrayGetCount(modes);
        if (hiDPI) {
            for (CFIndex i = 0; i < n; i++) {   // 精确：像素 w×h、逻辑 w/2×h/2、刷新率一致
                CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
                double mr = CGDisplayModeGetRefreshRate(m);
                if ((int)CGDisplayModeGetPixelWidth(m) == w && (int)CGDisplayModeGetPixelHeight(m) == h &&
                    (int)CGDisplayModeGetWidth(m) == w / 2 && (int)CGDisplayModeGetHeight(m) == h / 2 &&
                    (mr < 1.0 || fabs(mr - hz) < 1.5)) { best = m; break; }
            }
            if (!best) { // 退而求其次：只要像素分辨率对（2× 模式）
                for (CFIndex i = 0; i < n; i++) {
                    CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
                    if ((int)CGDisplayModeGetPixelWidth(m) == w && (int)CGDisplayModeGetPixelHeight(m) == h) { best = m; break; }
                }
            }
        } else {
            for (CFIndex i = 0; i < n; i++) {
                CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
                size_t mw = CGDisplayModeGetWidth(m), mh = CGDisplayModeGetHeight(m);
                double mr = CGDisplayModeGetRefreshRate(m);
                if ((int)mw == w && (int)mh == h && (mr < 1.0 || fabs(mr - hz) < 1.5)) { best = m; break; }
            }
            if (!best) { // 退而求其次：只要分辨率对
                for (CFIndex i = 0; i < n; i++) {
                    CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
                    if ((int)CGDisplayModeGetWidth(m) == w && (int)CGDisplayModeGetHeight(m) == h) { best = m; break; }
                }
            }
        }
    }

    CGDisplayConfigRef cfg = NULL;
    if (CGBeginDisplayConfiguration(&cfg) != kCGErrorSuccess) return;
    if (best) CGConfigureDisplayWithDisplayMode(cfg, did, best, NULL);
    // 解除镜像（若是镜像模式）
    if (CGDisplayMirrorsDisplay(did) != kCGNullDirectDisplay)
        CGConfigureDisplayMirrorOfDisplay(cfg, did, kCGNullDirectDisplay);
    if (placeRight) {
        CGRect mainB = CGDisplayBounds(CGMainDisplayID());
        CGConfigureDisplayOrigin(cfg, did, (int32_t)mainB.origin.x + (int32_t)mainB.size.width, (int32_t)mainB.origin.y);
    }
    CGError e = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
    if (modes) CFRelease(modes);
    if (e != kCGErrorSuccess) fprintf(stderr, "[-] CGCompleteDisplayConfiguration err=%d\n", (int)e);
}

#pragma mark - VideoToolbox

static void vtEncodeOutputLocked(void *refCon, void *sourceFrameRefCon, OSStatus status,
                                 VTEncodeInfoFlags infoFlags, CMSampleBufferRef sampleBuffer);

// 注意：VT 的完成回调可能跑在不同线程上。转换缓冲必须是进程内共享的静态变量并用锁保护：
// 之前 outbuf 是 __thread 而 outcap 是全局 —— 换线程后 outcap 已够大不再 realloc、outbuf 却是 NULL，
// 回调直接静默 return，表现为画面定格 3~11 秒（采集/编码计数照涨，seq 不前进）。
static pthread_mutex_t gVtMutex = PTHREAD_MUTEX_INITIALIZER;
static void vtOutputCallback(void *refCon, void *sourceFrameRefCon, OSStatus status,
                             VTEncodeInfoFlags infoFlags, CMSampleBufferRef sampleBuffer) {
    // 这一帧的编码（成功/失败/被丢）到此结束，允许投递下一帧
    if (atomic_load(&gInFlight) > 0) atomic_fetch_sub(&gInFlight, 1);
    pthread_mutex_lock(&gVtMutex);
    vtEncodeOutputLocked(refCon, sourceFrameRefCon, status, infoFlags, sampleBuffer);
    pthread_mutex_unlock(&gVtMutex);
}

static void vtEncodeOutputLocked(void *refCon, void *sourceFrameRefCon, OSStatus status,
                                 VTEncodeInfoFlags infoFlags, CMSampleBufferRef sampleBuffer) {
    (void)refCon; (void)sourceFrameRefCon;
    if (status != noErr) { atomic_fetch_add(&gVtErrors, 1); return; }
    if (infoFlags & kVTEncodeInfo_FrameDropped) { atomic_fetch_add(&gVtDropped, 1); return; }
    if (!sampleBuffer) return;
    atomic_fetch_add(&gEncFrames, 1);

    BOOL isKey = YES;
    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (att && CFArrayGetCount(att) > 0) {
        CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(att, 0);
        CFBooleanRef notSync = (CFBooleanRef)CFDictionaryGetValue(d, kCMSampleAttachmentKey_NotSync);
        if (notSync && CFBooleanGetValue(notSync)) isKey = NO;
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (!bb) { atomic_fetch_add(&gVtNoBB, 1); return; }
    size_t totalLen = CMBlockBufferGetDataLength(bb);
    atomic_store(&gVtLastLen, (uint64_t)totalLen);
    if (totalLen == 0) { atomic_fetch_add(&gVtEmpty, 1); return; }
    if (totalLen < 4) { atomic_fetch_add(&gVtTiny, 1); return; }
    size_t contiguous = 0;
    char *data = NULL;
    if (CMBlockBufferGetDataPointer(bb, 0, NULL, &contiguous, &data) != kCMBlockBufferNoErr || contiguous < totalLen) {
        if (contiguous < totalLen) {
            // 非连续：拷到临时缓冲
            static char *tmp = NULL; static size_t tmpCap = 0;
            if (tmpCap < totalLen) { tmp = realloc(tmp, totalLen); tmpCap = totalLen; }
            if (!tmp) return;
            CMBlockBufferCopyDataBytes(bb, 0, totalLen, tmp);
            data = tmp; contiguous = totalLen;
        } else return;
    }

    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sampleBuffer);
    static int cfgSent = 0;
    static uint8_t *outbuf = NULL; static size_t outcap = 0;
    size_t need = totalLen + 1024;
    if (outcap < need) { outbuf = realloc(outbuf, need); outcap = need; }
    if (!outbuf) return;

    size_t outLen = 0;
    int nalHdrLen = 4;
    if (gHdr && fd) {
        int nl = 4;
        if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, 0, NULL, NULL, NULL, &nl) == noErr && nl > 0) nalHdrLen = nl;
    }
    if (isKey && fd) {
        if (gHdr) {
            // HDR10 / HEVC Main10：每个关键帧前附 VPS + SPS + PPS（Annex-B），首次关键帧发 DCC1(codec=1, flags=HDR)
            const uint8_t *vps = NULL, *sps = NULL, *pps = NULL; size_t vpsLen = 0, spsLen = 0, ppsLen = 0; int nalLen = 4;
            if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, 0, &vps, &vpsLen, NULL, NULL) == noErr &&
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, 1, &sps, &spsLen, NULL, NULL) == noErr &&
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, 2, &pps, &ppsLen, NULL, NULL) == noErr) {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, 0, NULL, NULL, NULL, &nalLen);
                if (nalLen > 0) nalHdrLen = nalLen;
                const uint8_t* ps[3] = { vps, sps, pps }; size_t psz[3] = { vpsLen, spsLen, ppsLen };
                for (int i = 0; i < 3; i++) {
                    if (!ps[i] || psz[i] == 0) continue;
                    if (outLen + 4 + psz[i] > outcap) { outcap = (outLen + 4 + psz[i]) * 2 + 1024; outbuf = realloc(outbuf, outcap); if (!outbuf) return; }
                    outbuf[outLen++] = 0; outbuf[outLen++] = 0; outbuf[outLen++] = 0; outbuf[outLen++] = 1;
                    memcpy(outbuf + outLen, ps[i], psz[i]); outLen += psz[i];
                }
                if (!cfgSent) {
                    uint8_t cfgPkt[16];
                    memcpy(cfgPkt, "DCC1", 4);
                    put16(cfgPkt + 4, (uint16_t)gOutW); put16(cfgPkt + 6, (uint16_t)gOutH);
                    put16(cfgPkt + 8, (uint16_t)gFps);
                    cfgPkt[10] = 1;    // codec = HEVC Main10
                    cfgPkt[11] = 1;    // flags bit0 = HDR10 / PQ
                    put32(cfgPkt + 12, 0);   // HEVC 参数集随关键帧 Annex-B 下发，不再需要 avcC 负载
                    if (gSock >= 0) enqueueRaw(cfgPkt, 16, 1);
                    cfgSent = 1;
                    atomic_store(&gCfgSent, 1);
                    printf("\n[*] 已启用 HDR10 投屏: HEVC Main10 %dx%d@%d  BT.2020 + PQ (VPS %zuB SPS %zuB PPS %zuB)\n",
                           gOutW, gOutH, gFps, vpsLen, spsLen, ppsLen);
                }
            } else {
                atomic_fetch_add(&gVtErrors, 1);
            }
        } else {
            const uint8_t *sps = NULL, *pps = NULL; size_t spsLen = 0, ppsLen = 0; int nalLen = 4;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 0, &sps, &spsLen, NULL, NULL) == noErr &&
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 1, &pps, &ppsLen, NULL, NULL) == noErr) {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 0, NULL, NULL, NULL, &nalLen);
                if (nalLen > 0) nalHdrLen = nalLen;
                // 起始码 + SPS
                outbuf[outLen++] = 0; outbuf[outLen++] = 0; outbuf[outLen++] = 0; outbuf[outLen++] = 1;
                memcpy(outbuf + outLen, sps, spsLen); outLen += spsLen;
                outbuf[outLen++] = 0; outbuf[outLen++] = 0; outbuf[outLen++] = 0; outbuf[outLen++] = 1;
                memcpy(outbuf + outLen, pps, ppsLen); outLen += ppsLen;

                if (!cfgSent) {
                    // 发送 CFG 消息（含 avcC）
                    uint8_t avcc[128]; size_t avccLen = 0;
                    avcc[0] = 1; avcc[1] = sps[1]; avcc[2] = sps[2]; avcc[3] = sps[3];
                    avcc[4] = 0xFF; avcc[5] = 0xE1;
                    avcc[6] = (uint8_t)(spsLen >> 8); avcc[7] = (uint8_t)spsLen;
                    memcpy(avcc + 8, sps, spsLen); avccLen = 8 + spsLen;
                    avcc[avccLen++] = 1;
                    avcc[avccLen++] = (uint8_t)(ppsLen >> 8); avcc[avccLen++] = (uint8_t)ppsLen;
                    memcpy(avcc + avccLen, pps, ppsLen); avccLen += ppsLen;
                    uint8_t cfgPkt[16 + 128];
                    memcpy(cfgPkt, "DCC1", 4);
                    put16(cfgPkt + 4, (uint16_t)gOutW); put16(cfgPkt + 6, (uint16_t)gOutH);
                    put16(cfgPkt + 8, (uint16_t)gFps);  put16(cfgPkt + 10, 0);
                    put32(cfgPkt + 12, (uint32_t)avccLen);
                    memcpy(cfgPkt + 16, avcc, avccLen);
                    if (gSock >= 0) enqueueRaw(cfgPkt, 16 + avccLen, 1);
                    cfgSent = 1;
                    atomic_store(&gCfgSent, 1);
                }
            }
        }
    }

    // AVCC -> Annex-B
    size_t off = 0;
    while (off + (size_t)nalHdrLen <= totalLen) {
        uint32_t n = 0;
        for (int i = 0; i < nalHdrLen; i++) n = (n << 8) | (uint8_t)data[off + i];
        off += nalHdrLen;
        if (n == 0 || off + n > totalLen) break;
        if (outLen + 4 + n > outcap) {
            outcap = (outLen + 4 + n) * 2 + 1024;
            outbuf = realloc(outbuf, outcap);
            if (!outbuf) return;
        }
        outbuf[outLen++] = 0; outbuf[outLen++] = 0; outbuf[outLen++] = 0; outbuf[outLen++] = 1;
        memcpy(outbuf + outLen, data + off, n); outLen += n;
        off += n;
    }
    if (outLen == 0) { atomic_fetch_add(&gVtZeroOut, 1); return; }

    uint8_t hdr[24];
    memcpy(hdr, "DCF1", 4);
    put32(hdr + 4, atomic_fetch_add(&gSeq, 1));
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    uint64_t ptsUs = (uint64_t)(CMTimeGetSeconds(pts) * 1e6);
    put64(hdr + 8, ptsUs);
    hdr[16] = isKey ? 1 : 0; hdr[17] = hdr[18] = hdr[19] = 0;
    put32(hdr + 20, (uint32_t)outLen);

    if (gSock >= 0) enqueueFrame(hdr, (const uint8_t *)outbuf, outLen, isKey ? 1 : 0);
}

static int createCompressionSession(CMVideoCodecType codecType, NSDictionary *spec) {
    OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault, (int32_t)gOutW, (int32_t)gOutH,
        codecType, (__bridge CFDictionaryRef)spec, NULL, NULL,
        vtOutputCallback, NULL, &gSession);
    if (st == noErr && gSession) return 0;
    if (gSession) { CFRelease(gSession); gSession = NULL; }
    return (int)st;
}

static int setupEncoder(void) {
    CMVideoCodecType codecType = gHdr ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    // 1) 首选：低延迟 + 强制硬件编码（Apple Silicon / 具备 Quick Sync、AMD、NVIDIA 硬编的 Intel Mac）。
    // 2) 回退：标准硬件编码（部分旧款 Intel 机型不支持低延迟码控）。
    // 3) 再回退：不强制硬件，让 VideoToolbox 选择软件编码（虚拟机/无硬编设备时仍可投屏，但帧率降低）。
    int st = createCompressionSession(codecType, @{
        (__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl: @YES,
        (__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @YES,
    });
    if (st != 0) {
        fprintf(stderr, "[!] 低延迟硬件编码器初始化失败 (%d)，尝试标准硬件编码器...\n", st);
        st = createCompressionSession(codecType, @{
            (__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @YES,
        });
    }
    if (st != 0 && !gHdr) {
        fprintf(stderr, "[!] 硬件编码器不可用 (%d)，回退 VideoToolbox 软件编码（帧率与功耗会变差）\n", st);
        st = createCompressionSession(codecType, @{});
    }
    if (st != 0 || !gSession) {
        fprintf(stderr, "[-] VTCompressionSessionCreate(%s) failed: %d\n", gHdr ? "HEVC Main10" : "H.264", st);
        if (gSession) { CFRelease(gSession); gSession = NULL; }
        return -1;
    }

    VTSessionSetProperty(gSession, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(gSession, kVTCompressionPropertyKey_ProfileLevel,
                         gHdr ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_H264_High_AutoLevel);
    VTSessionSetProperty(gSession, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(gSession, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef)@(gFps * gKeyIntSec));
    VTSessionSetProperty(gSession, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, (__bridge CFTypeRef)@(gKeyIntSec));
    VTSessionSetProperty(gSession, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef)@(gFps));
    VTSessionSetProperty(gSession, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(gBitrateMbps * 1000000));
    // 码率平滑：0.5 秒窗口内最多放行 1.5× 平均码率（原来 1 秒 2× 窗口太大，关键帧/场景切换时会瞬间灌爆 Wi-Fi 造成卡顿）
    VTSessionSetProperty(gSession, kVTCompressionPropertyKey_DataRateLimits,
                         (__bridge CFTypeRef)@[ @(gBitrateMbps * 1000000 / 8 * 3 / 4), @(0.5) ]);
    VTSessionSetProperty(gSession, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
    if (gHdr) {
        // HDR10：BT.2020 容器 + SMPTE ST 2084 (PQ) 电光转换 + BT.2020 非恒定亮度矩阵
        VTSessionSetProperty(gSession, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_2020);
        VTSessionSetProperty(gSession, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ);
        VTSessionSetProperty(gSession, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_2020);
        // HDR10 母版显示元数据（24B 大端 SEI 载荷：DCI-P3 色域、1000 nits 峰值、0.0001 nits 黑位）+ 内容亮度（1000/400 nits）
        static const uint8_t kMastering[24] = {
            0x84, 0xD0, 0x3E, 0x80,   // R (0.680, 0.320)
            0x33, 0xC2, 0x86, 0xC4,   // G (0.265, 0.690)
            0x1D, 0x4C, 0x0B, 0xB8,   // B (0.150, 0.060)
            0x3D, 0x13, 0x40, 0x42,   // White (0.3127, 0.3290)
            0x00, 0x98, 0x96, 0x80,   // max luminance 1000 nits (1000 / 0.0001)
            0x00, 0x00, 0x00, 0x01    // min luminance 0.0001 nits
        };
        static const uint8_t kCll[4] = { 0x03, 0xE8, 0x01, 0x90 };   // MaxCLL 1000, MaxFALL 400
        NSData *mastering = [NSData dataWithBytes:kMastering length:sizeof(kMastering)];
        NSData *cll = [NSData dataWithBytes:kCll length:sizeof(kCll)];
        VTSessionSetProperty(gSession, kVTCompressionPropertyKey_MasteringDisplayColorVolume, (__bridge CFTypeRef)mastering);
        VTSessionSetProperty(gSession, kVTCompressionPropertyKey_ContentLightLevelInfo, (__bridge CFTypeRef)cll);
    } else {
        // 显式标注 BT.709 / TV range，让 Windows 解码端与我们的 shader 假设一致
        VTSessionSetProperty(gSession, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2);
        VTSessionSetProperty(gSession, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2);
        VTSessionSetProperty(gSession, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    }
    VTCompressionSessionPrepareToEncodeFrames(gSession);
    return 0;
}

static uint64_t gFrameIdx = 0;

#define BLK 32
static const int kStrongDelta = 5000;          // 32x32 块像素和变化超过它 = 强变化（光标/文字/窗口内容，平均每像素约 5）
static const int kWeakDelta = 400;             // 超过它但不到强变化 = 弱变化（壁纸渐变/时钟等低幅度动画）
static const int kManyWeakBlocks = 24;         // 弱变化块超过这么多 = 画面整体在变（如慢速滚动），按满帧率走
static const uint64_t kMinorRefreshNs = 500000000ULL;   // 只有少量弱变化时最多每 0.5s 编码一帧
// 把 Y 平面按 32x32 分块，求每块像素和（NEON 累加，4MB 画面约 0.2ms）。
// 用块差异来判断“画面是否真的变了”：桌面静止时壁纸渐变/时钟等微小动画只会让少量块的和
// 轻微变化（弱变化），而鼠标移动、打字、窗口滚动等会让块的和大幅变化（强变化）。
static int blockSums(const uint8_t* base, size_t w, size_t h, size_t bpr, uint32_t* out) {
    int bw = (int)((w + BLK - 1) / BLK), bh = (int)((h + BLK - 1) / BLK);
    if (bw > 256) bw = 256;
    memset(out, 0, sizeof(uint32_t) * (size_t)bw * (size_t)bh);
    int rowSum[256];
    for (size_t y = 0; y < h; y++) {
        const uint8_t* p = base + y * bpr;
        size_t x = 0; int bx = 0;
        for (; x + BLK <= w && bx < bw; x += BLK, bx++) {
#if defined(__aarch64__)
            uint8x16_t a = vld1q_u8(p + x), b = vld1q_u8(p + x + 16);
            uint16x8_t s = vaddl_u8(vget_low_u8(a), vget_high_u8(a));
            uint16x8_t t = vaddl_u8(vget_low_u8(b), vget_high_u8(b));
            s = vaddq_u16(s, t);
            rowSum[bx] = (int)vaddlvq_u16(s);
#elif defined(__x86_64__)
            const __m128i zero = _mm_setzero_si128();
            __m128i a = _mm_loadu_si128((const __m128i *)(p + x));
            __m128i b = _mm_loadu_si128((const __m128i *)(p + x + 16));
            __m128i s = _mm_add_epi64(_mm_sad_epu8(a, zero), _mm_sad_epu8(b, zero));
            rowSum[bx] = (int)(_mm_cvtsi128_si64(s) + _mm_cvtsi128_si64(_mm_unpackhi_epi64(s, s)));
#else
            int s = 0; for (int i = 0; i < BLK; i++) s += p[x + i]; rowSum[bx] = s;
#endif
        }
        if (x < w && bx < bw) { int s = 0; for (; x < w; x++) s += p[x]; rowSum[bx++] = s; }
        uint32_t* dst = out + (size_t)(y / BLK) * (size_t)bw;
        for (int i = 0; i < bx; i++) dst[i] += (uint32_t)rowSum[i];
    }
    return bw * bh;
}

// HDR 路径（x420 10-bit，16-bit 存储，10-bit 有效值位于高 10 位）：按 32x32 分块累加 16-bit 亮度原始值。
// 与 8-bit 版本相比，块和阈值需放大 64×4=256（<<6 对齐 × 10-bit/8-bit 幅度），否则微小变化也会被误判为强变化。
static int blockSums16(const uint16_t* base, size_t w, size_t h, size_t bprBytes, uint32_t* out) {
    int bw = (int)((w + BLK - 1) / BLK), bh = (int)((h + BLK - 1) / BLK);
    if (bw > 256) bw = 256;
    memset(out, 0, sizeof(uint32_t) * (size_t)bw * (size_t)bh);
    int rowSum[256];
    for (size_t y = 0; y < h; y++) {
        const uint8_t* rowp = (const uint8_t*)base + y * bprBytes;
        const uint16_t* p = (const uint16_t*)rowp;
        size_t x = 0; int bx = 0;
        for (; x + BLK <= w && bx < bw; x += BLK, bx++) {
#if defined(__aarch64__)
            uint16x8_t s = vld1q_u16(p + x);
            s = vaddq_u16(s, vld1q_u16(p + x + 8));
            s = vaddq_u16(s, vld1q_u16(p + x + 16));
            s = vaddq_u16(s, vld1q_u16(p + x + 24));
            rowSum[bx] = (int)vaddlvq_u16(s);
#elif defined(__x86_64__)
            const __m128i zero = _mm_setzero_si128();
            __m128i acc = zero;
            for (int k = 0; k < 4; k++) {
                __m128i v = _mm_loadu_si128((const __m128i *)(p + x + k * 8));
                acc = _mm_add_epi32(acc, _mm_unpacklo_epi16(v, zero));
                acc = _mm_add_epi32(acc, _mm_unpackhi_epi16(v, zero));
            }
            acc = _mm_add_epi32(acc, _mm_shuffle_epi32(acc, _MM_SHUFFLE(1, 0, 3, 2)));
            acc = _mm_add_epi32(acc, _mm_shuffle_epi32(acc, _MM_SHUFFLE(2, 3, 0, 1)));
            rowSum[bx] = _mm_cvtsi128_si32(acc);
#else
            int s = 0; for (int i = 0; i < BLK; i++) s += p[x + i]; rowSum[bx] = s;
#endif
        }
        if (x < w && bx < bw) { int s = 0; for (; x < w; x++) s += p[x]; rowSum[bx++] = s; }
        uint32_t* dst = out + (size_t)(y / BLK) * (size_t)bw;
        for (int i = 0; i < bx; i++) dst[i] += (uint32_t)rowSum[i];
    }
    return bw * bh;
}

#pragma mark - SCStream output

@interface DuoCastStreamOutput : NSObject <SCStreamOutput, SCStreamDelegate>
@end

@implementation DuoCastStreamOutput
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen) return;
    if (!sampleBuffer || !CMSampleBufferIsValid(sampleBuffer)) return;

    CFArrayRef arr = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    bool dirtyKnown = false, dirtyEmpty = false;
    if (arr && CFArrayGetCount(arr) > 0) {
        CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(arr, 0);
        CFNumberRef stNum = (CFNumberRef)CFDictionaryGetValue(d, (__bridge CFStringRef)SCStreamFrameInfoStatus);
        int st = 0;
        if (stNum && CFNumberGetValue(stNum, kCFNumberIntType, &st)) {
            if (st != SCFrameStatusComplete) return; // 空闲/空白帧等
        }
        // 系统给的「脏矩形」：这一帧相对上一帧被重绘/移动的区域（像素坐标）。
        // 数组为空 = 画面逐像素没变 —— 只是虚拟屏在按刷新率空转，内容与上一帧完全一样。
        CFArrayRef dr = (CFArrayRef)CFDictionaryGetValue(d, (__bridge CFStringRef)SCStreamFrameInfoDirtyRects);
        if (dr && CFGetTypeID(dr) == CFArrayGetTypeID()) {
            dirtyKnown = true;
            dirtyEmpty = (CFArrayGetCount(dr) == 0);
        }
    }
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pb || !gSession) return;
    atomic_fetch_add(&gCapFrames, 1);
    { static int logged = 0; if (!logged) { logged = 1;
        if (gUseExistingDisplay > 0) printf("\n[+] 采集帧: %zux%zu（已有显示器 #%d -> 推流 %dx%d）\n", CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), gUseExistingDisplay, gOutW, gOutH); else printf("\n[+] 采集帧: %zux%zu（虚拟屏 %dx%d -> 推流 %dx%d）\n", CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), gCanvasW, gCanvasH, gOutW, gOutH); } }
    
    // 背压：VideoToolbox 里最多同时 2 帧在途（流水线深度，减少“编码器刚好闲着”的气泡，提高吞吐）；
    // 再多就直接跳过这一帧。放在指纹计算之前，忙时连哈希都不做。
    uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (atomic_load(&gInFlight) >= 2) {
        uint64_t since = atomic_load(&gInFlightSinceNs);
        if (nowNs - since < 300000000ULL) { atomic_fetch_add(&gSkipBusy, 1); return; }
        atomic_fetch_add(&gVtErrors, 1);   // 完成回调丢失的兜底：超过 300ms 强制复位
        atomic_store(&gInFlight, 0);
    }

    // ---- 同帧/微变化跳过（内容自适应）----
    // 虚拟屏静止时仍会按刷新率空转出完整帧；但 macOS 桌面本身有持续的小动画（动态壁纸渐变、菜单栏时钟/图标），
    // 逐像素完全相同的帧几乎不存在。因此按 32x32 分块比较亮度“块和”：
    //   · 强变化块（光标移动、打字、点击、窗口内容更新）或大量弱变化块（慢速滚动等）→ 立刻编码发送，零延迟；
    //   · 仅少量弱变化块（壁纸/时钟这类肉眼几乎察觉不到的低幅度动画）→ 降频到每 0.5s 编码一帧慢慢刷新；
    //   · 完全没变化 → 直接跳过。
    // Windows 端继续显示上一帧，画面无失真；省掉的是 VideoToolbox 空转、Wi-Fi 带宽和 Windows 解码/上屏开销。
    BOOL quickSame = (dirtyKnown && dirtyEmpty);   // 系统脏矩形为空：逐像素相同
    int strongBlocks = 0, weakBlocks = 0;
    BOOL haveDiff = NO;
    if (!quickSame) {
        if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
            const uint8_t *ybase = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
            if (ybase) {
                static uint32_t prevBlk[256 * 256];
                static uint32_t curBlk[256 * 256];
                static int prevBw = 0, prevBh = 0;
                size_t ww = CVPixelBufferGetWidthOfPlane(pb, 0), wh = CVPixelBufferGetHeightOfPlane(pb, 0);
                size_t bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
                int bw = (int)((ww + BLK - 1) / BLK), bh = (int)((wh + BLK - 1) / BLK);
                if (gHdr) blockSums16((const uint16_t*)ybase, ww, wh, bpr, curBlk);
                else blockSums(ybase, ww, wh, bpr, curBlk);
                if (prevBw == bw && prevBh == bh) {
                    int scale = gHdr ? 256 : 1;
                    int strongThr = kStrongDelta * scale;
                    int weakThr = kWeakDelta * scale;
                    for (int i = 0; i < bw * bh; i++) {
                        int d = (int)curBlk[i] - (int)prevBlk[i];
                        if (d < 0) d = -d;
                        if (d > strongThr) strongBlocks++;
                        else if (d > weakThr) weakBlocks++;
                    }
                    haveDiff = YES;
                }
                prevBw = bw; prevBh = bh;
                memcpy(prevBlk, curBlk, sizeof(uint32_t) * (size_t)(bw * bh));
            }
            CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        }
    }
    static uint64_t lastEncNs = 0;
    BOOL firstOrKey = atomic_load(&gEncFrames) == 0 || atomic_load(&gNeedKey) != 0;
    BOOL skip = NO;
    if (!firstOrKey) {
        if (quickSame) {
            skip = YES;
        } else if (haveDiff) {
            BOOL bigChange = (strongBlocks >= 1) || (weakBlocks >= kManyWeakBlocks);
            if (!bigChange && nowNs - lastEncNs < kMinorRefreshNs) skip = YES;
        }
    }
    if (skip) {
        atomic_fetch_add(&gDupSkip, 1);
        return;
    }
    uint64_t encGapNs = lastEncNs ? (nowNs - lastEncNs) : 0;   // 距上一次真正编码过了多久（判断空闲->活跃切换）
    lastEncNs = nowNs;

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (!CMTIME_IS_VALID(pts)) pts = CMClockGetTime(CMClockGetHostTimeClock());

    // 关键帧：按时间间隔（默认 5s）而不是按帧号，实际帧率低于目标时也能准时出 IDR。
    // 但“空闲很久后的第一帧”不要强制 IDR：P 帧接着上一帧编就够了，避免每次唤醒都来一次几百 KB 的大突发。
    // 空闲期间的低频刷新帧同样不强制 IDR（只是把周期关键帧往后顺延）。
    static uint64_t nextKeyNs = 0;
    BOOL timerKeyDue = (nowNs >= nextKeyNs) && (encGapNs < 150000000ULL);
    BOOL forceKey = timerKeyDue;
    if (atomic_load(&gNeedKey)) forceKey = YES;
    CFDictionaryRef props = NULL;
    if (forceKey) {
        props = (__bridge CFDictionaryRef)@{
            (__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES
        };
    }
    atomic_store(&gInFlightSinceNs, nowNs);
    atomic_fetch_add(&gInFlight, 1);
    OSStatus est = VTCompressionSessionEncodeFrame(gSession, pb, pts, CMTimeMake(1, (int32_t)gFps), props, NULL, NULL);
    if (est != noErr) {
        atomic_fetch_sub(&gInFlight, 1);
        atomic_fetch_add(&gVtErrors, 1);
        static atomic_int logged = 0;
        if (atomic_fetch_add(&logged, 1) < 3) fprintf(stderr, "[!] EncodeFrame failed: %d\n", (int)est);
        return;   // 没交出去：不更新指纹，下一帧照常比较
    }
    if (forceKey) {
        nextKeyNs = nowNs + (uint64_t)gKeyIntSec * 1000000000ULL;
        atomic_store(&gNeedKey, 0);
    } else if (nowNs >= nextKeyNs) {
        nextKeyNs = nowNs + (uint64_t)gKeyIntSec * 1000000000ULL;   // 这次该出关键帧但属于空闲/唤醒首帧：顺延到下一个周期
    }
    gFrameIdx++;
}
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    if (error) fprintf(stderr, "[!] SCStream stopped: %s\n", error.localizedDescription.UTF8String);
    atomic_store(&gQuit, 1);
}
@end

static SCDisplay *findSCDisplay(CGDirectDisplayID did) {
    __block SCDisplay *res = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
        if (c) for (SCDisplay *d in c.displays) if (d.displayID == did) { res = d; break; }
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    return res;
}

// 创建并启动 SCStream。gHdr=1 时使用 SCK HDR 10-bit BT.2020/PQ 采集（macOS 15+，Apple Silicon）；
// 失败返回 nil 并填充 errOut，由调用方决定回退 SDR。
static SCStream *createCaptureStream(SCDisplay *scd, NSError **errOut) {
    if (errOut) *errOut = nil;
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:scd excludingWindows:@[]];
    SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
    cfg.width = gOutW; cfg.height = gOutH;
    cfg.minimumFrameInterval = CMTimeMake(1, (int32_t)gFps);
    cfg.queueDepth = 6;   // 必须 >=4：采集缓冲池太浅时，跳过编码（不把该帧交给 VideoToolbox）会耗尽池子导致 SCK 停止出帧
    // 默认（不转发）：虚拟屏是 Mac 的真实扩展屏，光标/点击/拖动都由 macOS 原生处理，
    // 所以采集必须带上原生光标（showsCursor=YES），Windows 上看到的就是真实指针。
    // 只有开启「转发键鼠到 Windows」时才隐藏光标，由 Windows 本地绘制注入的光标。
    cfg.showsCursor = gNoInput ? YES : NO;
    cfg.capturesAudio = NO;
    cfg.scalesToFit = NO;
    if (gHdr) {
        if (@available(macOS 15.0, *)) {
            // HDR10 管线：SCK 直接输出 x420（10-bit BT.2020/PQ，limited range），VideoToolbox 硬编直接消费
            cfg.captureDynamicRange = SCCaptureDynamicRangeHDRCanonicalDisplay;
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
            cfg.colorSpaceName = kCGColorSpaceITUR_2100_PQ;
            cfg.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_2020;
        } else {
            if (errOut) *errOut = [NSError errorWithDomain:@"DuoCast" code:1001 userInfo:@{NSLocalizedDescriptionKey: @"ScreenCaptureKit HDR capture requires macOS 15 or later"}];
            return nil;
        }
    } else {
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange; // 直接拿 NV12，省掉 BGRA→NV12 转换
        cfg.colorSpaceName = kCGColorSpaceSRGB;
    }
    if (@available(macOS 14.0, *)) {
        // HiDPI 虚拟屏：按原生像素（2×）采集，再做缩放，避免从逻辑分辨率放大导致发糊
        cfg.captureResolution = SCCaptureResolutionBest;
    }

    SCStream *st = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:nil];
    DuoCastStreamOutput *out = [DuoCastStreamOutput new];
    gStreamOutput = out;
    dispatch_queue_t q = dispatch_queue_create("duocast.capture", DISPATCH_QUEUE_SERIAL);
    NSError *err = nil;
    if (![st addStreamOutput:out type:SCStreamOutputTypeScreen sampleHandlerQueue:q error:&err]) {
        if (errOut) *errOut = err;
        return nil;
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSError *startErr = nil;
    [st startCaptureWithCompletionHandler:^(NSError *e) { startErr = e; dispatch_semaphore_signal(sem); }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    if (startErr) {
        if (errOut) *errOut = startErr;
        [st stopCaptureWithCompletionHandler:^(NSError *e) {}];
        return nil;
    }
    return st;
}

#pragma mark - Input forwarding

static void sendMouseMove(CGPoint loc, CGRect vb) {
    double nx = (loc.x - vb.origin.x) / fmax(vb.size.width - 1, 1.0);
    double ny = (loc.y - vb.origin.y) / fmax(vb.size.height - 1, 1.0);
    if (nx < 0) nx = 0; if (nx > 1) nx = 1;
    if (ny < 0) ny = 0; if (ny > 1) ny = 1;
    sendInput(0, (uint16_t)lround(nx * 65535.0), (uint16_t)lround(ny * 65535.0), NULL, 0);
}

// macOS keycode -> Windows VK（用于方向键/回车等特殊键以及 Cmd 组合）
static uint16_t specialVK(int64_t kc) {
    switch (kc) {
        case 53: return 0x1B;  // esc
        case 36: return 0x0D;  // return
        case 76: return 0x0D;  // keypad enter
        case 48: return 0x09;  // tab
        case 51: return 0x08;  // delete(backspace)
        case 117: return 0x2E; // fn-delete
        case 49: return 0x20;  // space
        case 123: return 0x25; // left
        case 124: return 0x27; // right
        case 125: return 0x28; // down
        case 126: return 0x26; // up
        case 115: return 0x24; // home
        case 119: return 0x23; // end
        case 116: return 0x21; // pageup
        case 121: return 0x22; // pagedown
        case 122: return 0x70; // F1
        case 120: return 0x71; // F2
        case 99:  return 0x72; // F3
        case 118: return 0x73; // F4
        case 96:  return 0x74; // F5
        case 97:  return 0x75; // F6
        case 98:  return 0x76; // F7
        case 100: return 0x77; // F8
        case 101: return 0x78; // F9
        case 109: return 0x79; // F10
        case 103: return 0x7A; // F11
        case 111: return 0x7B; // F12
        default: return 0;
    }
}

// macOS 字母/数字键 keycode -> Windows VK（Cmd 组合键用：Cmd+C → Ctrl+C）
static uint16_t cmdLetterVK(int64_t kc) {
    switch (kc) {
        case 0: return 'A'; case 11: return 'B'; case 8: return 'C'; case 2: return 'D';
        case 14: return 'E'; case 3: return 'F'; case 5: return 'G'; case 4: return 'H';
        case 34: return 'I'; case 38: return 'J'; case 40: return 'K'; case 37: return 'L';
        case 46: return 'M'; case 45: return 'N'; case 31: return 'O'; case 35: return 'P';
        case 12: return 'Q'; case 15: return 'R'; case 1: return 'S'; case 17: return 'T';
        case 32: return 'U'; case 9: return 'V'; case 13: return 'W'; case 7: return 'X';
        case 16: return 'Y'; case 6: return 'Z';
        case 18: return '1'; case 19: return '2'; case 20: return '3'; case 21: return '4';
        case 23: return '5'; case 22: return '6'; case 26: return '7'; case 28: return '8';
        case 25: return '9'; case 29: return '0';
        default: return 0;
    }
}

static void sendKey(uint16_t vk, BOOL down) {
    sendInput(8, vk, down ? 1 : 0, NULL, 0);
}

static CGEventRef eventTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef ev, void *refcon) {
    if (gNoInput) return ev;
    CGRect vb = CGDisplayBounds(gDisplayID);

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (gEventTap) CGEventTapEnable(gEventTap, true);
        return ev;
    }

    CGPoint loc = CGEventGetLocation(ev);
    BOOL inside = CGRectContainsPoint(vb, loc);

    switch (type) {
        case kCGEventMouseMoved: {
            atomic_exchange(&gInside, inside ? 1 : 0);
            if (inside) sendMouseMove(loc, vb);
            return ev; // 不吞掉移动事件，让系统光标可以进入/离开虚拟屏
        }
        case kCGEventLeftMouseDragged:
        case kCGEventRightMouseDragged:
        case kCGEventOtherMouseDragged: {
            atomic_exchange(&gInside, inside ? 1 : 0);
            // 拖动中即使指针划出虚拟屏边界也继续转发（坐标在 sendMouseMove 里钳制到边缘）：
            // 否则一旦拖出边界鼠标移动就断了、Windows 那边左键还按着 —— 表现为“拖动卡住/漂移/粘滞”
            if (inside || gDragMask) sendMouseMove(loc, vb);
            return ev;
        }
        case kCGEventLeftMouseDown:   if (inside) { sendMouseMove(loc, vb); sendInput(1, 0, 0, NULL, 0); gDragMask |= 1; return NULL; } break;
        case kCGEventLeftMouseUp:     if (inside || (gDragMask & 1)) { sendInput(2, 0, 0, NULL, 0); gDragMask &= ~1; return NULL; } break;
        case kCGEventRightMouseDown:  if (inside) { sendMouseMove(loc, vb); sendInput(3, 0, 0, NULL, 0); gDragMask |= 2; return NULL; } break;
        case kCGEventRightMouseUp:    if (inside || (gDragMask & 2)) { sendInput(4, 0, 0, NULL, 0); gDragMask &= ~2; return NULL; } break;
        case kCGEventOtherMouseDown:  if (inside) { sendMouseMove(loc, vb); sendInput(5, 0, 0, NULL, 0); gDragMask |= 4; return NULL; } break;
        case kCGEventOtherMouseUp:    if (inside || (gDragMask & 4)) { sendInput(6, 0, 0, NULL, 0); gDragMask &= ~4; return NULL; } break;
        case kCGEventScrollWheel: {
            if (inside) {
                int64_t dy = CGEventGetIntegerValueField(ev, kCGScrollWheelEventDeltaAxis1);
                int64_t dx = CGEventGetIntegerValueField(ev, kCGScrollWheelEventDeltaAxis2);
                if (dy < -100) dy = -100; if (dy > 100) dy = 100;
                if (dy != 0) sendInput(7, (uint16_t)(int16_t)dy, 0, NULL, 0);
                if (dx != 0) sendInput(7, 0, (uint16_t)(int16_t)dx, NULL, 0);
                return NULL;
            }
            break;
        }
        case kCGEventKeyDown:
        case kCGEventKeyUp: {
            if (!atomic_load(&gInside)) break;
            int64_t kc = CGEventGetIntegerValueField(ev, kCGKeyboardEventKeycode);
            CGEventFlags fl = CGEventGetFlags(ev);
            BOOL down = (type == kCGEventKeyDown);

            // Cmd 组合键 → Ctrl 组合键
            if ((fl & kCGEventFlagMaskCommand) && !(fl & kCGEventFlagMaskControl)) {
                uint16_t vk = cmdLetterVK(kc);
                if (vk) {
                    if (down) {
                        sendKey(0xA2, YES); sendKey(vk, YES); sendKey(vk, NO); sendKey(0xA2, NO);
                    }
                    return NULL;
                }
            }
            uint16_t vk = specialVK(kc);
            if (vk) {
                sendKey(vk, down);
                return NULL;
            }
            // 普通字符走 Unicode 文本（只在按下的那一半发，避免 Windows 重复两次）
            if (down) {
                UniChar buf[8]; UniCharCount n = 0;
                CGEventKeyboardGetUnicodeString(ev, 8, &n, buf);
                if (n > 0 && !(fl & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl)))
                    sendInput(9, 0, 0, buf, (uint32_t)(n * sizeof(UniChar)));
            }
            return NULL;
        }
        default: break;
    }
    return ev;
}

static int setupEventTap(void) {
    if (gNoInput) return 0;
    NSDictionary *opts = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
    BOOL trusted = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    if (!trusted) {
        fprintf(stderr, "[!] 未获得「辅助功能」权限：键鼠转发已禁用。\n"
                        "    请到 系统设置 → 隐私与安全性 → 辅助功能 里勾选运行本程序的终端(App)，然后重新运行。\n");
        gNoInput = 1;
        return 0;
    }
    CGEventMask mask = CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventLeftMouseDown) |
        CGEventMaskBit(kCGEventLeftMouseUp) | CGEventMaskBit(kCGEventRightMouseDown) |
        CGEventMaskBit(kCGEventRightMouseUp) | CGEventMaskBit(kCGEventOtherMouseDown) |
        CGEventMaskBit(kCGEventOtherMouseUp) | CGEventMaskBit(kCGEventLeftMouseDragged) |
        CGEventMaskBit(kCGEventRightMouseDragged) | CGEventMaskBit(kCGEventOtherMouseDragged) |
        CGEventMaskBit(kCGEventScrollWheel) | CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);

    gEventTap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, eventTapCallback, NULL);
    if (!gEventTap) {
        fprintf(stderr, "[!] CGEventTapCreate failed (需要辅助功能权限)，键鼠转发禁用\n");
        gNoInput = 1;
        return 0;
    }
    gEventTapSrc = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, gEventTap, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), gEventTapSrc, kCFRunLoopCommonModes);
    CGEventTapEnable(gEventTap, true);
    return 0;
}

#pragma mark - Main

static void usage(const char *prog) {
    fprintf(stderr,
        "DuoCast macOS 发送端\n"
        "用法: %s --host <Windows IP> [选项]\n"
        "  --host <ip>           Windows 接收端地址（必填）\n"
        "  --port <n>            TCP 端口，默认 47777\n"
        "  --bind-ip <ip>        指定本机出口网卡 IP（有线/雷电桥直连且同时开着 Wi-Fi 时强制走有线，可省略）\n"
        "  --canvas <WxH>        虚拟显示器像素分辨率，默认 2880x1800\n"
        "  --hidpi               虚拟屏 HiDPI 2× 渲染：逻辑分辨率 = canvas 的一半（2880x1800 → 逻辑 1440x900），\n"
        "                        实际按 canvas 像素渲染（接近 Mac 视网膜屏的锐度）\n"
        "  --res <WxH>           采集/编码分辨率，默认 1920x1200；可与 canvas 不同，采集端等比缩放\n"
        "                        （推荐 2560x1600：2K 屏 1:1，编码 ~90fps；canvas 2880x1800 会缩到 2560x1600 再编码）\n"
        "  --fps <n>             帧率，默认 120\n"
        "  --bitrate <mbps>      码率 Mbps，默认 40\n"
        "  --keyint <sec>        关键帧间隔秒，默认 2\n"
        "  --no-input            不转发键鼠\n"
        "  --display <id>        使用已有显示器 id（不创建虚拟屏）\n"
        "  --hdr                 启用 HDR10 投屏（SCK 10-bit BT.2020/PQ 采集 + HEVC Main10 编码，需 Apple Silicon + macOS 15+；\n"
        "                        不支持时自动回退 SDR H.264；默认关闭）\n", prog);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        setvbuf(stdout, NULL, _IONBF, 0);   // 被 GUI 通过管道拉起时也要实时输出
        setvbuf(stderr, NULL, _IONBF, 0);
        const char *host = NULL;
        int port = 47777;

        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--host") && i + 1 < argc) host = argv[++i];
            else if (!strcmp(argv[i], "--port") && i + 1 < argc) port = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--bind-ip") && i + 1 < argc) gBindIp = argv[++i];
            else if (!strcmp(argv[i], "--canvas") && i + 1 < argc) sscanf(argv[++i], "%dx%d", &gCanvasW, &gCanvasH);
            else if (!strcmp(argv[i], "--res") && i + 1 < argc) sscanf(argv[++i], "%dx%d", &gOutW, &gOutH);
            else if (!strcmp(argv[i], "--fps") && i + 1 < argc) gFps = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--bitrate") && i + 1 < argc) gBitrateMbps = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--keyint") && i + 1 < argc) gKeyIntSec = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--simloss") && i + 1 < argc) gSimLossPct = atoi(argv[++i]);   // 调试：模拟无线丢包
            else if (!strcmp(argv[i], "--simdrop") && i + 1 < argc) gSimDropSeq = atoi(argv[++i]);   // 调试：丢弃整帧
            else if (!strcmp(argv[i], "--no-input")) gNoInput = 1;
            else if (!strcmp(argv[i], "--hidpi")) gHiDPI = 1;
            else if (!strcmp(argv[i], "--hdr")) gHdr = 1;
            else if (!strcmp(argv[i], "--display") && i + 1 < argc) { gUseExistingDisplay = atoi(argv[++i]); gNoInput = 1; }
            else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) { usage(argv[0]); return 0; }
        }
        if (!host) { usage(argv[0]); return 1; }
        if (gHdr) {
            bool hdrSupported = false;
#if defined(__aarch64__)
            if (@available(macOS 15.0, *)) hdrSupported = true;
#endif
            if (!hdrSupported) {
                fprintf(stderr, "[!] HDR10 采集需要 Apple Silicon + macOS 15+，当前设备不支持，自动回退 SDR H.264\n");
                gHdr = 0;
            }
        }

        // ---- 1. 显示器：创建虚拟屏并设置模式/位置 ----
        if (gUseExistingDisplay > 0) {
            gDisplayID = (CGDirectDisplayID)gUseExistingDisplay;
        } else {
            printf("[*] 创建虚拟显示器 %dx%d@%d%s ...\n", gCanvasW, gCanvasH, gFps, gHiDPI ? "（HiDPI 2× 渲染）" : "");
            gDisplayID = createVirtualDisplay(gCanvasW, gCanvasH, (double)gFps, gHiDPI);
            if (gDisplayID == kCGNullDirectDisplay) {
                fprintf(stderr, "[-] 创建虚拟显示器失败，退出\n");
                return 1;
            }
            usleep(300 * 1000);
            configureDisplay(gDisplayID, gCanvasW, gCanvasH, (double)gFps, 1, gHiDPI);
            usleep(300 * 1000);
        }
        {
            CGDisplayModeRef curMode = CGDisplayCopyDisplayMode(gDisplayID);
            if (curMode) {
                printf("[+] 显示器 ID=%u 逻辑: %zux%zu  像素: %zux%zu  刷新率: %.1fHz%s\n", gDisplayID,
                       CGDisplayModeGetWidth(curMode), CGDisplayModeGetHeight(curMode),
                       CGDisplayModeGetPixelWidth(curMode), CGDisplayModeGetPixelHeight(curMode),
                       CGDisplayModeGetRefreshRate(curMode),
                       (CGDisplayModeGetWidth(curMode) != CGDisplayModeGetPixelWidth(curMode)) ? "  HiDPI" : "");
                CFRelease(curMode);
            } else {
                printf("[+] 显示器 ID=%u\n", gDisplayID);
            }
        }

        // ---- 2. 连接 Windows 接收端 ----
        struct sockaddr_in sa; memset(&sa, 0, sizeof(sa));
        sa.sin_family = AF_INET; sa.sin_port = htons((uint16_t)port);
        if (inet_pton(AF_INET, host, &sa.sin_addr) != 1) { fprintf(stderr, "[-] 非法 IP: %s\n", host); return 1; }

        // 每次重试都用全新的 socket：macOS 的本地网络策略(NECP)首次放行前会让 connect 立即失败，
        // 同一个 socket 失败后继续 connect 会卡在 EADDRINUSE，导致接收端已 accept 但发送端一直等到超时。
        if (gBindIp && gBindIp[0]) printf("[*] 绑定本地出口网卡：%s\n", gBindIp);
        int fd = -1;
        for (int attempt = 0; attempt < 60; attempt++) {
            int s = socket(AF_INET, SOCK_STREAM, 0);
            if (s < 0) { perror("socket"); return 1; }
            if (bindLocalIPv4(s) != 0) { close(s); return 1; }
            if (connect(s, (struct sockaddr *)&sa, sizeof(sa)) == 0) { fd = s; break; }
            close(s);
            if (attempt == 0) printf("[*] 等待 Windows 接收端 %s:%d ...\n", host, port);
            usleep(300 * 1000);
        }
        if (fd < 0) { fprintf(stderr, "[-] 连接 %s:%d 失败，请确认接收端已启动。\n", host, port); return 1; }
        int one = 1; setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        int sndbuf = 256 * 1024; setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));   // TCP 只剩 CFG/键鼠小包，缓冲小一点延迟更低
        gSock = fd;
        printf("[+] 已连接 %s:%d\n", host, port);
        atomic_store(&gAbrMbps, gBitrateMbps);
        trySetupUdp(fd, &sa);
        startNetWriter();

        // ---- 3. 编码器 ----
        if (setupEncoder() != 0) {
            if (gHdr) {
                fprintf(stderr, "[!] HEVC Main10 HDR 编码器初始化失败，自动回退 SDR H.264\n");
                gHdr = 0;
                if (setupEncoder() != 0) return 1;
            } else return 1;
        }
        if (gHdr)
            printf("[+] 编码器就绪: HEVC Main10 HDR10 (BT.2020/PQ) %dx%d@%d  %d Mbps (低延迟模式, 关键帧间隔 %ds)\n",
                   gOutW, gOutH, gFps, gBitrateMbps, gKeyIntSec);
        else
            printf("[+] 编码器就绪: H.264 %dx%d@%d  %d Mbps (低延迟模式, 关键帧间隔 %ds)\n", gOutW, gOutH, gFps, gBitrateMbps, gKeyIntSec);

        // ---- 4. ScreenCaptureKit 采集 ----
        SCDisplay *scd = findSCDisplay(gDisplayID);
        if (!scd) { fprintf(stderr, "[-] ScreenCaptureKit 找不到显示器 %u（缺少屏幕录制权限？）\n", gDisplayID); return 1; }

        NSError *err = nil;
        gStream = createCaptureStream(scd, &err);
        if (!gStream && gHdr) {
            // HDR 采集启动失败（显示器/虚拟屏不支持 HDR 采集等）：自动回退 SDR H.264，保证投屏可用
            fprintf(stderr, "[!] HDR10 采集启动失败: %s，自动回退 SDR H.264\n", err ? err.localizedDescription.UTF8String : "unknown");
            gHdr = 0;
            if (gSession) { VTCompressionSessionInvalidate(gSession); CFRelease(gSession); gSession = NULL; }
            if (setupEncoder() != 0) return 1;
            printf("[+] 已回退 SDR: H.264 %dx%d@%d  %d Mbps\n", gOutW, gOutH, gFps, gBitrateMbps);
            err = nil;
            gStream = createCaptureStream(scd, &err);
        }
        if (!gStream) {
            fprintf(stderr, "[-] 采集流启动失败: %s\n"
                            "    请确认已给运行本程序的终端(App)开启「屏幕录制」权限（系统设置→隐私与安全性→屏幕录制）。\n",
                    err ? err.localizedDescription.UTF8String : "unknown");
            return 1;
        }
        printf("[+] 采集已启动（%s；虚拟屏模式：把窗口拖到虚拟屏 / 或把虚拟屏镜像为扩展屏；已有显示器模式：推送该屏当前画面）\n", gHdr ? "HDR10 10-bit BT.2020/PQ" : "SDR 8-bit");

        // ---- 5. 键鼠转发 ----
        setupEventTap();
        if (!gNoInput) printf("[+] 键鼠转发已启用：光标进入虚拟屏区域后，鼠标/键盘输入会发给 Windows\n");
        else printf("[+] 键鼠转发：关闭（鼠标/键盘由 macOS 原生操作虚拟屏内容，光标随画面一起显示在 Windows 上）\n");

        // ---- 6. 统计定时器 ----
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0), NSEC_PER_SEC, NSEC_PER_MSEC * 100);
        dispatch_source_set_event_handler(timer, ^{
            static uint64_t lastCap = 0, lastEnc = 0, lastBytes = 0, lastDup = 0;
            uint64_t c = atomic_load(&gCapFrames), e = atomic_load(&gEncFrames), b = atomic_load(&gBytesSent);
            uint64_t dup = atomic_load(&gDupSkip);
            double mbps = (b - lastBytes) * 8.0 / 1e6;
            int abr = atomic_load(&gAbrMbps);
            if (abr <= 0) abr = gBitrateMbps;

            // ---- ABR 自适应码率：无线拥塞（丢帧/重传多/帧排队延迟高）就降 20%，连续 3 秒健康再慢慢探回配置值 ----
            {
                static int goodStreak = 0;
                static uint64_t lastDrops = 0, lastNack = 0, lastKeyReq = 0, lastAbrChange = 0;
                uint64_t lagUs = atomic_exchange(&gLagMaxUs, 0);
                uint64_t drops = atomic_load(&gDropNet), nacks = atomic_load(&gNackReq), kreqs = atomic_load(&gKeyReqs);
                uint64_t dDrops = drops - lastDrops, dNack = nacks - lastNack, dKeyReq = kreqs - lastKeyReq;
                lastDrops = drops; lastNack = nacks; lastKeyReq = kreqs;
                int cfgMax = gBitrateMbps;
                int minAbr = cfgMax / 4; if (minAbr < 6) minAbr = 6;
                int newAbr = abr;
                uint64_t nowMs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000;
                if (gUdpMode) {
                    // 只有"真拥塞"才降码率：接收端确实丢帧了 / 发送排队 >45ms / 连续关键帧请求 / NACK 风暴。
                    // 偶发一次关键帧请求、单次 18ms 的排队峰值不算拥塞（之前任何一项都会直接打八折，50→20 乱跳）。
                    bool congested = (dDrops >= 1) || (lagUs > 120000) || (dKeyReq >= 2) || (dNack >= 80);
                    if (congested) {
                        newAbr = abr * 85 / 100; if (newAbr < minAbr) newAbr = minAbr;
                        goodStreak = 0;
                    } else if (lagUs < 100000 && dKeyReq == 0 && dNack < 20) {
                        if (++goodStreak >= 2) {
                            goodStreak = 0;
                            if (abr < cfgMax && nowMs - lastAbrChange > 1500) {
                                int inc = (cfgMax - abr) / 5; if (inc < 1) inc = 1;
                                newAbr = abr + inc; if (newAbr > cfgMax) newAbr = cfgMax;
                            }
                        }
                    } else goodStreak = 0;
                }
                if (newAbr != abr) {
                    abr = newAbr; lastAbrChange = nowMs;
                    atomic_store(&gAbrMbps, abr);
                    if (gSession) {
                        VTSessionSetProperty(gSession, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(abr * 1000000));
                        VTSessionSetProperty(gSession, kVTCompressionPropertyKey_DataRateLimits,
                                             (__bridge CFTypeRef)@[ @(abr * 1000000 / 8 * 3 / 4), @(0.5) ]);
                    }
                    printf("\n[*] ABR 自适应码率 → %d Mbps（配置 %d Mbps；排队峰值 %llu ms，重传 +%llu，关键帧请求 +%llu，丢帧 +%llu）\n",
                           abr, gBitrateMbps, lagUs / 1000, dNack, dKeyReq, dDrops);
                }
            }

            printf("\r[状态] %s | 采集 %llu fps | 编码 %llu fps | 发送 %.1f Mbps | seq=%u | 丢帧 vt=%llu busy=%llu net=%llu err=%llu | %s %d/%d Mbps 重传 %llu | 同帧跳过 %llu  ",
                   gHdr ? "HDR10" : "SDR",
                   c - lastCap, e - lastEnc, mbps, atomic_load(&gSeq),
                   atomic_load(&gVtDropped), atomic_load(&gSkipBusy), atomic_load(&gDropNet), atomic_load(&gVtErrors),
                   gUdpMode ? "UDP" : "TCP", abr, gBitrateMbps, atomic_load(&gRetransFrags), dup - lastDup);
            fflush(stdout);
            lastCap = c; lastEnc = e; lastBytes = b; lastDup = dup;
        });
        dispatch_resume(timer);

        // ---- 7. 信号 & 主循环 ----
        dispatch_source_t sigSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigSrc, ^{ atomic_store(&gQuit, 1); });
        dispatch_resume(sigSrc);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t sigSrc2 = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigSrc2, ^{ atomic_store(&gQuit, 1); });
        dispatch_resume(sigSrc2);
        signal(SIGTERM, SIG_IGN);

        while (!atomic_load(&gQuit)) {
            @autoreleasepool {
                [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            }
        }

        printf("\n[*] 正在退出...\n");
        dispatch_source_cancel(timer);
        [gStream stopCaptureWithCompletionHandler:^(NSError *e) {}];
        if (gSession) { VTCompressionSessionInvalidate(gSession); CFRelease(gSession); gSession = NULL; }
        if (gEventTap) { CGEventTapEnable(gEventTap, false); }
        // 停止网络写线程，再关 socket
        atomic_store(&gNetStop, 1);
        pthread_mutex_lock(&gNetMutex); pthread_cond_broadcast(&gNetCond); pthread_mutex_unlock(&gNetMutex);
        if (gNetStarted) { pthread_join(gNetThread, NULL); gNetStarted = 0; }
        if (gUdpThreadStarted) { pthread_join(gUdpThread, NULL); gUdpThreadStarted = 0; }
        if (gUdpSock >= 0) { close(gUdpSock); gUdpSock = -1; }
        if (gSock >= 0) close(gSock);
        for (int i = 0; i < HIST_SLOTS; i++) { free(gHistData[i]); gHistData[i] = NULL; }
        gVirtualDisplay = nil;
    }
    return 0;
}