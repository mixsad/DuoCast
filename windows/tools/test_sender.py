#!/usr/bin/env python3
"""DuoCast test sender: replays an Annex-B H.264 file over the DuoCast protocol."""
import socket, struct, sys, time

path = sys.argv[1]
port = int(sys.argv[2]) if len(sys.argv) > 2 else 47777
fps = int(sys.argv[3]) if len(sys.argv) > 3 else 120
loop = float(sys.argv[4]) if len(sys.argv) > 4 else 1.0   # seconds to send (loops file)

data = open(path, "rb").read()

# split Annex-B into NAL units
nals = []
i = 0
starts = []
while i < len(data) - 3:
    if data[i] == 0 and data[i+1] == 0 and data[i+2] == 1:
        starts.append(i + 3)
        i += 3
    else:
        i += 1
for k, s in enumerate(starts):
    e = starts[k+1] - 3 if k + 1 < len(starts) else len(data)
    while e > s and data[e-1] == 0:
        e -= 1
    nals.append(data[s:e])

sps = pps = None
frames = []
cur = b""
for n in nals:
    t = n[0] & 0x1F
    if t == 7: sps = n
    elif t == 8: pps = n
    elif t in (1, 5):
        hdr = b""
        if t == 5:
            hdr = b"\x00\x00\x00\x01" + sps + b"\x00\x00\x00\x01" + pps
        frames.append((t == 5, hdr + b"\x00\x00\x00\x01" + n))
print(f"nals={len(nals)} frames={len(frames)} sps={len(sps)} pps={len(pps)}")

avcc = bytes([1, sps[1], sps[2], sps[3], 0xFF, 0xE1]) + struct.pack(">H", len(sps)) + sps + bytes([1]) + struct.pack(">H", len(pps)) + pps

s = socket.create_connection(("127.0.0.1", port), timeout=5)
s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
# CFG
s.sendall(b"DCC1" + struct.pack("<HHHHI", 1920, 1200, fps, 0, len(avcc)) + avcc)

t0 = time.time()
seq = 0
sent = 0
interval = 1.0 / fps
next_t = t0
while time.time() - t0 < loop:
    for key, payload in frames:
        now = time.time()
        if now < next_t:
            time.sleep(next_t - now)
        next_t += interval
        if next_t < time.time() - 0.25:
            next_t = time.time()   # resync after stalls
        pts = int((time.time() - t0) * 1e6)
        hdr = b"DCF1" + struct.pack("<IQB3xI", seq, pts, 1 if key else 0, len(payload))
        s.sendall(hdr + payload)
        seq += 1
        sent += 1
        if time.time() - t0 >= loop:
            break
print(f"sent {sent} frames in {time.time()-t0:.2f}s => {sent/(time.time()-t0):.1f} fps")
s.close()