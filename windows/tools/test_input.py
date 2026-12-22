#!/usr/bin/env python3
"""Send a few DuoCast input messages to a local receiver (for testing input injection)."""
import socket, struct, sys, time

port = int(sys.argv[1]) if len(sys.argv) > 1 else 47777
s = socket.create_connection(("127.0.0.1", port), timeout=3)
s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

def send(t, a=0, b=0, payload=b""):
    hdr = b"DCI1" + struct.pack("<B3xHHI", t, a, b, len(payload))
    s.sendall(hdr + payload)

send(0, 32768, 32768)          # mouse move to center
time.sleep(0.2)
send(0, 40000, 30000)          # mouse move somewhere else
time.sleep(0.2)
send(7, 3, 0)                  # wheel up 3 notches
time.sleep(0.2)
print("sent input test messages")
s.close()