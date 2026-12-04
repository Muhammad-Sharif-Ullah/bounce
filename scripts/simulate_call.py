#!/usr/bin/env python3
"""Send fake call events to Bounce (Mac listener) for demos and tests.

The Mac speaks mutual TLS (protocol v2), so the simulator has its own client identity, an EC
P-256 self-signed certificate created with openssl on the first run, and pins the Mac by the
SHA-256 of its certificate (`mac.fp`, lowercase hex) in --identity-dir.

  python3 scripts/simulate_call.py --pair     # pair by 6-digit code (open "Pair a phone" first)
  python3 scripts/simulate_call.py            # send a fake call as the paired simulator
  python3 scripts/simulate_call.py --push a.pdf --push b.zip   # send files to the Mac in parallel
  python3 scripts/simulate_call.py --fetch --out-dir /tmp/in   # accept the Mac's next file_offer
"""
import argparse
import base64
import hashlib
import json
import os
import socket
import ssl
import subprocess
import sys
import time

PROTOCOL_VERSION = 2
NONCE_LENGTH = 16
DEFAULT_IDENTITY_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".sim-identity")
# TLS 1.2 is restricted to these (global constraints); TLS 1.3 suites are unaffected.
TLS12_CIPHERS = ":".join([
    "ECDHE-ECDSA-AES128-GCM-SHA256",
    "ECDHE-ECDSA-AES256-GCM-SHA384",
    "ECDHE-ECDSA-CHACHA20-POLY1305",
])


class SimError(Exception):
    """A failure with a message for the user; exits non-zero."""


# MARK: - Encoding and the pairing code (mirrors mac/Sources/BounceCore/Security/Pairing.swift)

def b64url(data):
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


def from_b64url_strict(text, byte_count):
    """URL alphabet only, no padding, exact length, canonical; else None."""
    if not isinstance(text, str) or len(text) != (byte_count * 4 + 2) // 3:
        return None
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    if any(ch not in alphabet for ch in text):
        return None
    try:
        data = base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
    except ValueError:
        return None
    if len(data) != byte_count or b64url(data) != text:
        return None
    return data


def pairing_code(mac_fp, phone_fp, phone_nonce, mac_nonce):
    digest = hashlib.sha256(b"bounce-pair-v2" + mac_fp + phone_fp + phone_nonce + mac_nonce).digest()
    return "%06d" % (int.from_bytes(digest[:4], "big") % 1000000)


def self_test():
    code = pairing_code(b"\x01" * 32, b"\x02" * 32, b"\x03" * 16, b"\x04" * 16)
    commit = b64url(hashlib.sha256(b"\x03" * 16).digest())
    ok = code == "809176" and commit == "Y5n22GOwj0ZSs0LC4TULTAHikTMtnYTYS1db9ycol9I"
    ok = ok and from_b64url_strict(commit, 32) == hashlib.sha256(b"\x03" * 16).digest()
    ok = ok and from_b64url_strict(commit + "=", 32) is None
    print("self-test:", "ok" if ok else "FAILED", "code=" + code, "commit=" + commit)
    return 0 if ok else 1


# MARK: - Identity

class Identity:
    def __init__(self, directory):
        self.dir = os.path.abspath(directory)
        self.key = os.path.join(self.dir, "key.pem")
        self.cert = os.path.join(self.dir, "cert.pem")
        self.mac_fp_path = os.path.join(self.dir, "mac.fp")

    def ensure(self):
        """Creates the client key and certificate on the first run."""
        if os.path.exists(self.key) and os.path.exists(self.cert):
            return
        os.makedirs(self.dir, mode=0o700, exist_ok=True)
        os.chmod(self.dir, 0o700)
        cmd = ["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
               "-nodes", "-keyout", self.key, "-out", self.cert, "-days", "3650",
               "-subj", "/CN=Bounce simulator"]
        try:
            result = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        except OSError as exc:
            raise SimError("cannot run openssl to create the simulator identity: %s" % exc)
        if result.returncode != 0:
            raise SimError("openssl failed to create the simulator identity:\n"
                           + result.stderr.decode(errors="replace"))
        os.chmod(self.key, 0o600)
        print("created simulator identity in", self.dir, flush=True)

    def fingerprint(self):
        """SHA-256 of the certificate DER."""
        with open(self.cert) as f:
            der = ssl.PEM_cert_to_DER_cert(f.read())
        return hashlib.sha256(der).digest()

    def device_id(self):
        return "sim-" + self.fingerprint().hex()[:16]

    def pinned_mac(self):
        try:
            with open(self.mac_fp_path) as f:
                value = f.read().strip().lower()
        except FileNotFoundError:
            return None
        try:
            fp = bytes.fromhex(value)
        except ValueError:
            raise SimError("%s is not a hex fingerprint; pair again with --pair" % self.mac_fp_path)
        if len(fp) != 32:
            raise SimError("%s is not a SHA-256 fingerprint; pair again with --pair" % self.mac_fp_path)
        return fp

    def pin_mac(self, fp):
        tmp = self.mac_fp_path + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(fp.hex() + "\n")
        os.replace(tmp, self.mac_fp_path)


# MARK: - Connection

class Channel:
    """One mutual-TLS connection carrying newline-delimited JSON."""

    def __init__(self, sock):
        self.sock = sock
        self.buffer = b""
        der = sock.getpeercert(binary_form=True)
        if not der:
            raise SimError("the Mac sent no certificate")
        self.mac_fp = hashlib.sha256(der).digest()

    @staticmethod
    def open(host, port, identity, timeout=5):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE   # self-signed: pinned by fingerprint instead
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.set_ciphers(TLS12_CIPHERS)
        context.load_cert_chain(identity.cert, identity.key)
        try:
            raw = socket.create_connection((host, port), timeout=timeout)
        except OSError as exc:
            raise SimError("cannot reach %s:%d: %s\nstart Bounce on the Mac first" % (host, port, exc))
        try:
            sock = context.wrap_socket(raw)
        except (ssl.SSLError, OSError) as exc:
            raw.close()
            raise SimError("TLS handshake with %s:%d failed: %s\n"
                           "the Mac refused this simulator: it is not paired, or pairing is not open "
                           "(run with --pair while \"Pair a phone\" is open)" % (host, port, exc))
        return Channel(sock)

    def send(self, payload):
        payload = dict(payload, v=PROTOCOL_VERSION)
        line = json.dumps(payload)
        self.sock.sendall((line + "\n").encode())
        print("->", line, flush=True)

    def receive(self, timeout):
        """The next JSON message, or None if the Mac closed the connection."""
        self.sock.settimeout(timeout)
        while b"\n" not in self.buffer:
            try:
                chunk = self.sock.recv(65536)
            except socket.timeout:
                raise SimError("timed out waiting for the Mac")
            except (ssl.SSLError, OSError):
                return None
            if not chunk:
                return None
            self.buffer += chunk
        line, self.buffer = self.buffer.split(b"\n", 1)
        line = line.strip()
        if not line:
            return self.receive(timeout)
        print("<-", line.decode(errors="replace"), flush=True)
        try:
            return json.loads(line)
        except ValueError:
            raise SimError("the Mac sent a line that is not JSON")

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


# MARK: - Pairing by code

def pair(args, identity):
    """Commit-then-reveal code pairing. Writes mac.fp only after `paired ok:true`."""
    channel = Channel.open(args.host, args.port, identity)
    phone_fp = identity.fingerprint()
    try:
        np = os.urandom(NONCE_LENGTH)
        # A pairing-only connection may carry only pair, pair_nonce and pair_confirm.
        channel.send({"type": "pair", "mode": "code", "commit": b64url(hashlib.sha256(np).digest()),
                      "device": args.device, "deviceId": identity.device_id()})
        reply = channel.receive(timeout=15)
        if reply is None:
            raise SimError("the Mac closed the connection; is \"Pair a phone\" open?")
        if reply.get("type") == "paired" and reply.get("ok") is not True:
            raise SimError("pairing refused: %s" % reply.get("message", "unknown reason"))
        nm = from_b64url_strict(reply.get("nonce"), NONCE_LENGTH) if reply.get("type") == "pair_code" else None
        if nm is None:
            raise SimError("expected pair_code with a %d-byte nonce, got %s" % (NONCE_LENGTH, reply.get("type")))

        channel.send({"type": "pair_nonce", "nonce": b64url(np)})
        code = pairing_code(channel.mac_fp, phone_fp, np, nm)
        print("code: %s" % code, flush=True)
        print("Mac fingerprint: %s" % channel.mac_fp.hex(), flush=True)

        if not args.yes:
            try:
                input("Check that the Mac shows %s, click Pair there, then press Enter here "
                      "(Ctrl-C if the codes differ): " % code)
            except (EOFError, KeyboardInterrupt):
                print()
                channel.send({"type": "pair_confirm", "ok": False})
                raise SimError("pairing cancelled")
        channel.send({"type": "pair_confirm", "ok": True})

        while True:
            message = channel.receive(timeout=150)
            if message is None:
                raise SimError("the Mac closed the connection before confirming the pairing")
            kind = message.get("type")
            if kind == "pair_confirm":
                if message.get("ok") is not True:
                    raise SimError("the codes were rejected on the Mac")
                continue   # informational: the Mac user confirmed
            if kind == "paired":
                if message.get("ok") is not True:
                    raise SimError("pairing failed: %s" % message.get("message", "unknown reason"))
                identity.pin_mac(channel.mac_fp)
                print("paired with %s; pinned its fingerprint in %s"
                      % (message.get("name", "Mac"), identity.mac_fp_path), flush=True)
                return 0
            raise SimError("unexpected %s while pairing" % kind)
    finally:
        # The Mac closes pairing-only connections; normal use reconnects.
        channel.close()


# MARK: - Fake call

def connect_paired(args, identity):
    pinned = identity.pinned_mac()
    if pinned is None:
        raise SimError("no pinned Mac in %s: pair first with\n  python3 %s --pair"
                       % (identity.mac_fp_path, sys.argv[0]))
    channel = Channel.open(args.host, args.port, identity)
    if channel.mac_fp != pinned:
        channel.close()
        raise SimError("Mac fingerprint mismatch: expected %s, got %s\n"
                       "this is not the Mac you paired with; pair again with --pair if it is"
                       % (pinned.hex(), channel.mac_fp.hex()))
    return channel


def simulate_call(args, identity):
    channel = connect_paired(args, identity)
    try:
        channel.send({"type": "hello", "device": args.device, "deviceId": identity.device_id(),
                      "android": "15", "transport": "usb", "ts": time.time()})
        # With TLS 1.3 an unpaired client learns of its rejection only on read: a pong proves
        # the Mac accepted this connection.
        channel.send({"type": "ping", "ts": time.time()})
        while True:
            message = channel.receive(timeout=5)
            if message is None:
                raise SimError("the Mac closed the connection: this simulator is not paired "
                               "(pair with --pair)")
            if message.get("type") == "pong":
                break
        time.sleep(0.3)
        channel.send({"type": "call", "state": "ringing", "number": args.number, "ts": time.time()})
        time.sleep(3.0)

        if args.no_answer:
            channel.send({"type": "call", "state": "missed", "number": args.number, "ts": time.time()})
        else:
            channel.send({"type": "call", "state": "answered", "number": args.number, "ts": time.time()})
            time.sleep(4.0)
            channel.send({"type": "call", "state": "ended", "number": args.number,
                          "ts": time.time(), "durationSec": 4})
        time.sleep(0.5)
    except (ssl.SSLError, OSError) as exc:
        raise SimError("connection to the Mac lost: %s" % exc)
    finally:
        channel.close()
    return 0


# MARK: - Files

CHUNK = 256 * 1024


def read_exact(channel, count, sink):
    """Reads exactly `count` raw bytes after the header line into `sink`; False on early close."""
    if channel.buffer:
        take = channel.buffer[:count]
        channel.buffer = channel.buffer[count:]
        sink(take)
        count -= len(take)
    channel.sock.settimeout(60)
    while count > 0:
        try:
            chunk = channel.sock.recv(min(CHUNK, count))
        except (ssl.SSLError, OSError):
            return False
        if not chunk:
            return False
        sink(chunk)
        count -= len(chunk)
    return True


def push_file(args, identity, path, offer_id, index, results):
    """One file on its own TLS connection: file_push header, the bytes, then wait for file_done."""
    name = os.path.basename(path)
    size = os.path.getsize(path)
    started = time.time()
    try:
        channel = connect_paired(args, identity)
    except SimError as exc:
        results.append((name, False, str(exc), 0, 0.0))
        return
    try:
        channel.send({"type": "file_push", "id": offer_id, "index": index, "name": name, "size": size,
                      "mime": "application/octet-stream"})
        sent = 0
        with open(path, "rb") as f:
            while sent < size:
                if args.stall_after is not None and sent >= args.stall_after:
                    print("stalled %s after %d bytes" % (name, sent), flush=True)
                    while True:
                        time.sleep(60)
                block = f.read(CHUNK if args.stall_after is None else min(CHUNK, args.stall_after - sent))
                if not block:
                    break
                channel.sock.sendall(block)
                sent += len(block)
        reply = channel.receive(timeout=120)
        elapsed = max(time.time() - started, 1e-6)
        if reply is None or reply.get("type") != "file_done":
            results.append((name, False, "no file_done", sent, elapsed))
        else:
            results.append((name, reply.get("ok") is True, reply.get("message", ""), sent, elapsed))
    except (ssl.SSLError, OSError, SimError) as exc:
        results.append((name, False, str(exc), 0, time.time() - started))
    finally:
        channel.close()


def report(kind, results):
    ok = True
    for name, success, message, count, elapsed in results:
        rate = count / elapsed / 1e6 if elapsed > 0 else 0.0
        print("%s file_done ok=%s name=%s bytes=%d seconds=%.3f MB/s=%.1f%s"
              % (kind, success, name, count, elapsed, rate, (" message=" + message) if message else ""),
              flush=True)
        ok = ok and success
    return 0 if ok else 1


def push_files(args, identity):
    """Pushes every --push file in parallel, one TLS connection each."""
    import threading
    import uuid
    offer_id = str(uuid.uuid4())
    results = []
    started = time.time()
    threads = [threading.Thread(target=push_file, args=(args, identity, path, offer_id, i, results))
               for i, path in enumerate(args.push)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    total = sum(r[3] for r in results)
    elapsed = max(time.time() - started, 1e-6)
    print("push total bytes=%d seconds=%.3f MB/s=%.1f" % (total, elapsed, total / elapsed / 1e6), flush=True)
    return report("push", results)


def fetch_file(args, identity, offer_id, index, name, results):
    """file_fetch on its own connection; saves to --out-dir and confirms with file_done."""
    started = time.time()
    try:
        channel = connect_paired(args, identity)
    except SimError as exc:
        results.append((name, False, str(exc), 0, 0.0))
        return
    try:
        channel.send({"type": "file_fetch", "id": offer_id, "index": index})
        header = channel.receive(timeout=30)
        if header is None:
            results.append((name, False, "closed", 0, time.time() - started))
            return
        if header.get("type") == "file_done":
            results.append((name, header.get("ok") is True, header.get("message", ""), 0, time.time() - started))
            return
        size = header.get("size")
        if header.get("type") != "file_data" or not isinstance(size, int) or size < 0:
            results.append((name, False, "expected file_data", 0, time.time() - started))
            return
        safe = os.path.basename(name) or "file"
        target = os.path.join(args.out_dir, safe)
        with open(target, "wb") as f:
            complete = read_exact(channel, size, f.write)
        if not complete:
            os.unlink(target)
            results.append((name, False, "connection closed early", 0, time.time() - started))
            return
        channel.send({"type": "file_done", "ok": True})
        time.sleep(0.2)
        results.append((name, True, "", size, max(time.time() - started, 1e-6)))
    except (ssl.SSLError, OSError, SimError) as exc:
        results.append((name, False, str(exc), 0, time.time() - started))
    finally:
        channel.close()


def fetch_offered(args, identity):
    """Connects like a phone, waits for a file_offer and fetches every file in parallel."""
    import threading
    if not args.out_dir:
        raise SimError("--fetch needs --out-dir")
    os.makedirs(args.out_dir, exist_ok=True)
    control = connect_paired(args, identity)
    try:
        control.send({"type": "hello", "device": args.device, "deviceId": identity.device_id(),
                      "android": "15", "transport": "usb", "ts": time.time()})
        print("waiting for file_offer", flush=True)
        while True:
            message = control.receive(timeout=60)
            if message is None:
                raise SimError("the Mac closed the connection")
            if message.get("type") == "file_offer":
                break
        offer_id = message.get("id")
        results = []
        threads = [threading.Thread(target=fetch_file,
                                    args=(args, identity, offer_id, f.get("index"), f.get("name", "file"), results))
                   for f in message.get("files", [])]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        return report("fetch", results)
    finally:
        control.close()


def fetch_raw(args, identity):
    """Sends one file_fetch for --fetch-raw ID:INDEX and prints the Mac's first reply."""
    offer_id, _, index = args.fetch_raw.rpartition(":")
    channel = connect_paired(args, identity)
    try:
        channel.send({"type": "file_fetch", "id": offer_id, "index": int(index)})
        reply = channel.receive(timeout=15)
        print("fetch-raw reply:", json.dumps(reply), flush=True)
        return 0
    finally:
        channel.close()


def main():
    parser = argparse.ArgumentParser(description="Simulate an Android phone calling a Mac")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--number", default="+15550109999")
    parser.add_argument("--device", default="Pixel 9a (simulator)")
    parser.add_argument("--loop", action="store_true", help="repeat forever")
    parser.add_argument("--no-answer", action="store_true", help="ring then miss the call")
    parser.add_argument("--pair", action="store_true",
                        help="pair with the Mac by 6-digit code (open \"Pair a phone\" on the Mac first)")
    parser.add_argument("--yes", action="store_true",
                        help="with --pair: confirm the code without waiting for Enter (automation)")
    parser.add_argument("--identity-dir", default=DEFAULT_IDENTITY_DIR,
                        help="client key, certificate and pinned Mac fingerprint (default: %(default)s)")
    parser.add_argument("--self-test", action="store_true", help="check the code computation and exit")
    parser.add_argument("--push", action="append", metavar="FILE",
                        help="send FILE to the Mac (repeatable; files go in parallel, one connection each)")
    parser.add_argument("--stall-after", type=int, metavar="BYTES",
                        help="with --push: stop sending after BYTES and hang (to test interrupted transfers)")
    parser.add_argument("--fetch", action="store_true",
                        help="connect, wait for a file_offer from the Mac and fetch every file into --out-dir")
    parser.add_argument("--out-dir", help="with --fetch: where fetched files are saved")
    parser.add_argument("--fetch-raw", metavar="ID:INDEX", help="send one file_fetch and print the reply")
    args = parser.parse_args()

    if args.self_test:
        return self_test()

    identity = Identity(args.identity_dir)
    try:
        identity.ensure()
        if args.pair:
            return pair(args, identity)
        if args.push:
            return push_files(args, identity)
        if args.fetch:
            return fetch_offered(args, identity)
        if args.fetch_raw:
            return fetch_raw(args, identity)
        while True:
            simulate_call(args, identity)
            if not args.loop:
                return 0
            time.sleep(2)
    except SimError as exc:
        print("error:", exc, file=sys.stderr, flush=True)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
