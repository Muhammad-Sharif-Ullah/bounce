#!/usr/bin/env python3
"""Send fake call events to DroidBridge (Mac listener) for demos and tests."""
import argparse
import json
import socket
import sys
import time


def send(sock, payload):
    sock.sendall((json.dumps(payload) + "\n").encode())
    print("->", json.dumps(payload), flush=True)


def main():
    parser = argparse.ArgumentParser(description="Simulate an Android phone calling a Mac")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--number", default="+15550109999")
    parser.add_argument("--device", default="Pixel 9a (simulator)")
    parser.add_argument("--loop", action="store_true", help="repeat forever")
    parser.add_argument("--no-answer", action="store_true", help="ring then miss the call")
    args = parser.parse_args()

    while True:
        try:
            sock = socket.create_connection((args.host, args.port), timeout=5)
            break
        except OSError as exc:
            print(f"cannot reach {args.host}:{args.port}: {exc}", file=sys.stderr)
            print("start the listener first: make cli-run", file=sys.stderr)
            return 1

    now = time.time()
    send(sock, {
        "v": 1,
        "type": "hello",
        "device": args.device,
        "android": "15",
        "transport": "usb",
        "ts": now,
    })
    time.sleep(0.3)
    send(sock, {"v": 1, "type": "call", "state": "ringing", "number": args.number, "ts": time.time()})
    time.sleep(3.0)

    if args.no_answer:
        send(sock, {"v": 1, "type": "call", "state": "missed", "number": args.number, "ts": time.time()})
    else:
        send(sock, {"v": 1, "type": "call", "state": "answered", "number": args.number, "ts": time.time()})
        time.sleep(4.0)
        send(sock, {
            "v": 1,
            "type": "call",
            "state": "ended",
            "number": args.number,
            "ts": time.time(),
            "durationSec": 4,
        })

    time.sleep(0.5)
    sock.close()

    if args.loop:
        time.sleep(2)
        return main()
    return 0


if __name__ == "__main__":
    sys.exit(main())
