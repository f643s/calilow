#!/usr/bin/env python3
"""Read raw s16le PCM from the iPhone mic tunnel and write it to stdout.

Pipe it into a virtual source, e.g.:

    iproxy 22222 22222 &
    python3 rx.py | pacat --raw --format=s16le --rate=48000 --channels=1 \
        --device=iphone_sink --latency-msec=5
"""
import socket
import struct
import sys

HOST, PORT = "127.0.0.1", 22222
HEADER = struct.Struct("<4sIII")  # magic "IMIC", sample rate, channels, format (1 = s16le)


def main() -> int:
    try:
        sock = socket.create_connection((HOST, PORT))
    except OSError as e:
        print(f"rx: cannot connect to {HOST}:{PORT} ({e}). Is `iproxy 22222 22222` running?", file=sys.stderr)
        return 1
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    hdr = b""
    while len(hdr) < HEADER.size:
        chunk = sock.recv(HEADER.size - len(hdr))
        if not chunk:
            print("rx: connection closed before header", file=sys.stderr)
            return 1
        hdr += chunk

    magic, rate, channels, fmt = HEADER.unpack(hdr)
    if magic != b"IMIC":
        print(f"rx: bad magic {magic!r}", file=sys.stderr)
        return 1
    if fmt != 1:
        print(f"rx: unsupported format id {fmt}", file=sys.stderr)
        return 1
    print(f"rx: {rate} Hz, {channels} ch, s16le — streaming to stdout", file=sys.stderr, flush=True)

    out = sys.stdout.buffer
    try:
        while True:
            data = sock.recv(4096)
            if not data:
                break
            out.write(data)
            out.flush()  # per-chunk flush; block buffering on stdout would add latency
    except (BrokenPipeError, KeyboardInterrupt):
        pass
    finally:
        sock.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
