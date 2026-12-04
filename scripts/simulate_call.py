#!/usr/bin/env python3
"""Send fake call events to Bounce (Mac listener) for demos and tests.

The Mac speaks mutual TLS (protocol v2), so the simulator has its own client identity, an EC
P-256 self-signed certificate created with openssl on the first run, and pins the Mac by the
SHA-256 of its certificate (`mac.fp`, lowercase hex) in --identity-dir.

  python3 scripts/simulate_call.py --pair     # pair by 6-digit code (open "Pair a phone" first)
  python3 scripts/simulate_call.py            # send a fake call as the paired simulator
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
    args = parser.parse_args()

    if args.self_test:
        return self_test()

    identity = Identity(args.identity_dir)
    try:
        identity.ensure()
        if args.pair:
            return pair(args, identity)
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
