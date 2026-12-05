# Secure pairing, encryption and file sharing — design

Date: 2026-12-04 · Status: draft for approval · Applies to: `android/`, `mac/`, `docs/PROTOCOL.md`

## Intent

Bounce is used every day on ordinary home/office Wi-Fi shared with other
people. Today everything travels as plaintext NDJSON on TCP 8765 and anyone
on the network can connect, show fake calls, or answer the phone's `BOUNCE?`
discovery broadcast, pose as the Mac, receive every notification and make the
phone dial or reply. The owner wants:

1. **Security for all of Bounce** — nobody on the network can read, tamper
   with, impersonate or sit in the middle; only devices the user approved can
   connect, send commands or push files. USB stays optional: Wi-Fi alone must
   be just as safe.
2. **File sharing** both ways (phone → Mac, Mac → phone), several files at
   once, as fast as the link allows, using concurrency.

Security comes first; file sharing is built on the secured connection.

## Goals

- One-time pairing per phone/Mac pair, then automatic encrypted reconnects
  (same "it just reconnects" feel as today).
- Pairing by **QR code** (main path) or **6-digit code comparison**
  (fallback, no camera needed). Manual Mac IP entry (exists today) still
  works and can be combined with code pairing.
- Mutual authentication on every connection, USB included (any local process
  on the Mac can reach 127.0.0.1).
- "Forget this device" on both sides.
- Send multiple files in either direction, transfers running in parallel,
  progress + cancel on both sides, received files saved safely.
- No third-party runtime dependencies on Android (project rule); none added
  on Mac either.

## Non-goals (this round)

- Phone-hosted private network (Android LocalOnlyHotspot). Future work; the
  design must not depend on which network carries the traffic so it can plug
  in later.
- AirDrop interop (not possible for third-party apps).
- Folders, resuming interrupted transfers, internet/cloud relay.
- Compatibility with pre-2.0 phone apps: after upgrading, old clients can no
  longer connect. Accepted by the owner.

## Anti-goals (failure even if it "works")

- Any path where an unpaired device can connect, inject events, send
  commands or deliver files.
- A pairing flow an attacker on the same Wi-Fi can silently intercept (MITM).
- Received files opened, executed or installed automatically.
- Home-made cryptography.
- A noticeably slower transfer because of encryption.

## Approaches considered

| | Approach | Verdict |
|---|---|---|
| **A** | Platform TLS 1.3 with per-device self-signed identity certificates, mutually pinned after pairing; pairing by QR (carries Mac fingerprint + one-time secret) or 6-digit code derived from both fingerprints | **Chosen.** Only option that meets "no MITM" with built-in APIs; hardware AES so no speed cost. Costs the most code (pairing UI on both apps). |
| B | One shared password typed on both devices | Rejected: real passwords are brute-forceable offline; MITM possible at setup. |
| C | Own scheme (ECDH + AES-GCM by hand) | Rejected: home-made protocol is where security bugs come from; X25519 not built into Android 8. |

The owner picked A, then added QR pairing, with the code as no-camera fallback.

## Design

### Identity

- Each device creates one long-lived identity on first launch of the new
  version: an EC P-256 key pair plus a self-signed X.509 certificate.
  - Android: generated in **AndroidKeyStore** (non-exportable); the keystore
    produces the self-signed certificate itself.
  - Mac: P-256 key stored as a file readable only by the user (mode 0600) in
    `~/Library/Application Support/Bounce/identity/`, not the Keychain: the
    app is ad-hoc signed, its signature changes every build, and Keychain
    access tied to it would prompt or fail after each update, forcing every
    phone to re-pair. *(Claude's call; revisit if the app gets Developer ID
    signing.)* macOS has no "make a certificate" API, so a small DER encoder
    builds the self-signed cert, signed with the key. *(Builder's call how;
    keep it minimal and isolated in one file.)*
- A device's **fingerprint** = SHA-256 of its certificate DER. This is its
  identity everywhere (trust lists, `deviceId` on Mac side, codes).
- The phone's existing `deviceId` (ANDROID_ID) stays as the display/routing
  key the Mac model already uses; trust is decided only by fingerprint.

### Transport

- Same TCP port **8765**, now **TLS**, mutual (client certificate
  required). TLS 1.3 where both sides support it; Android 8–9 (API 26–28)
  lacks TLS 1.3 without a third-party provider, so those phones use
  **TLS 1.2 restricted to ECDHE-ECDSA with AES-GCM or ChaCha20-Poly1305**,
  pinned the same way. Nothing older is accepted. *(Claude's call: keeps
  minSdk 26; with ECDHE + AEAD + pinning, 1.2 meets every anti-goal.)* Mac: Network.framework `NWProtocolTLS` with a custom verify
  block. Android: `SSLSocket` with custom `KeyManager` (keystore identity) and
  `TrustManager` (pinned fingerprint).
- Protocol version bumps to **`v: 2`**. Inside TLS the NDJSON control
  messages are unchanged apart from the additions below.
- Mac accepts a TLS session from an **unknown** client certificate only
  while pairing mode is open, and then only the pairing messages; anything
  else closes the connection. Outside pairing mode unknown certs are rejected
  in the TLS handshake.
- Phone talks only to the Mac fingerprint(s) it has paired with. Discovery
  (`BOUNCE?` / reply) becomes an address hint only: the reply adds the Mac's
  fingerprint prefix (`BOUNCE:8765:<first 16 hex of fp>`) so a phone paired
  with several Macs picks the right one; TLS pinning is what actually decides.
- USB (`adb reverse`) uses exactly the same TLS + pairing.

### Pairing

Mac: popover gets **"Pair a phone"** (also shown automatically on the
"waiting for phone" screen when no phone is paired). It opens pairing mode
for **2 minutes** and shows a window with the QR code and the code-pairing
instructions (see mockup).

**QR path (main)**
1. Mac generates a fresh 128-bit one-time secret `S` and shows a QR
   (CoreImage `CIQRCodeGenerator`) encoding
   `bounce://pair?v=2&n=<mac name>&h=<ip1,ip2,…>&p=8765&fp=<mac fp, base64url>&s=<S, base64url>`.
2. User scans with the phone's **system camera**; the URL opens Bounce via an
   intent filter for the `bounce` scheme (no in-app scanner, no library).
   Some camera apps (e.g. Google Lens) show such links as text instead of
   opening the app; on those phones the code path is the way to pair
   (owner accepted this fallback).
3. Phone connects to one of the hosts, pinning
   `fp` from the QR, presenting its own cert, and sends
   `{"v":2,"type":"pair","mode":"qr","proof":<HMAC-SHA256(S, macFp‖phoneFp)>,"device":…,"deviceId":…}`.
   It never tries USB loopback in QR mode: with `adb reverse` off any app on
   the phone can listen on `127.0.0.1:8765` and fire a `bounce://pair` link with
   its own `fp` (code mode still may, since the user compares a code).
4. Mac verifies the proof against the open session's `S`, stores the phone,
   replies `{"type":"paired","ok":true,"name":<mac name>}`. Phone stores the
   Mac. No user confirmation needed: possession of the on-screen secret is the
   proof. `S` is single-use and expires with pairing mode.

**Code path (fallback, no camera)**
1. On the phone: **"Pair with code"** in the app. It finds the Mac by
   discovery or manual IP, connects with TLS accepting the presented Mac cert
   *for this session only*, picks 16 fresh random bytes `Np` and sends
   `{"v":2,"type":"pair","mode":"code","device":…,"deviceId":…,"commit":<base64url(SHA-256(Np))>}`.
   A missing commit, or one that is not strict unpadded base64url of 32 bytes
   (43 characters), fails the attempt (`paired ok:false`, "Pairing failed",
   close).
2. Mac stores the commit, picks 16 fresh random bytes `Nm` for this attempt
   and replies `{"v":2,"type":"pair_code","nonce":<base64url(Nm)>}`. It shows
   no code yet, but the phone already holds the one code slot. Another phone's
   `pair` meanwhile is refused *and* aborts the holder's attempt (it counts
   toward the cap below); both phones are told "Another device is pairing
   with this Mac. Don't approve any code on the Mac; try again." and the Mac
   warns "Two phones tried to pair at once — try again".
3. Phone reveals `{"v":2,"type":"pair_nonce","nonce":<base64url(Np)>}`. The
   Mac accepts exactly one `pair_nonce` per attempt, only after `pair_code`
   and only from the pairing phone, and checks in constant time that `Np` is
   16 bytes (strict base64url, 22 characters) and SHA-256(`Np`) equals the
   commit; anything else fails as above.
   A phone that gets `pair_code` without a valid 16-byte nonce fails too.
4. Both sides compute `code` = big-endian UInt32 of the first 4 bytes of
   SHA-256(UTF-8 `"bounce-pair-v2"` ‖ macFp ‖ phoneFp ‖ Np ‖ Nm), mod 1 000 000,
   zero-padded to 6 digits, and display it: the phone right after sending
   `pair_nonce`, the Mac right after checking it. A MITM substitutes
   certificates on both legs, but it must commit to its `Np` towards the Mac
   before it learns `Nm`, and it learns the phone's `Np` only after it sent
   its own `Nm` to the phone (commitment-based short authentication string,
   as in Bluetooth numeric comparison). The commitment alone is not enough:
   on the Mac leg the MITM, once it has `Nm`, can compute the Mac's code
   before revealing, and silently abort and reconnect for a fresh `Nm`
   whenever it would not match the code the real phone shows. So **each
   pairing window allows at most 3 failed code attempts**: every attempt that
   got `pair_code` and then ends without success (closed connection before or
   after the reveal, bad reveal, early or duplicate message, cancel or reject
   on either side) counts against the window, and the third closes it
   visibly ("Pairing failed — open Pair a phone again"); any later `pair` on
   it is refused. A new window starts at 0. This bounds a MITM to about
   3 × 10⁻⁶ per window, and each window needs the user to open it again.
5. User checks the codes match and taps **Pair** on both. Each side sends
   `{"type":"pair_confirm","ok":true}`; only when both confirmations arrive
   do both store the other's fingerprint. Cancel / mismatch / timeout →
   nothing stored.

**Stored trust**
- Mac: list of paired phones `{fingerprint, name, deviceId, pairedAt}` in
  `~/Library/Application Support/Bounce/trusted-phones.json` (0600), next to
  the identity. The menu app and the `bounce` CLI share both, so the CLI
  works with phones paired in the menu app; the CLI does not pair itself and
  says "pair in the Bounce menu app" when nothing is paired. *(Claude's call.)*
- **Reinstalled phone** (new fingerprint, same `deviceId`): it must pair again
  like a new phone. Once that pairing succeeds, it replaces the old trust
  entry with the same `deviceId` and keeps that phone's history and colour.
  Nothing is replaced without a completed pairing. *(Claude's call.)*
- Phone: paired Mac(s) `{fingerprint, name, lastHosts}` in `Prefs`.
- **Forget**: Mac — per-phone context menu "Forget phone" (closes its
  connection, removes trust). Phone — "Forget this Mac" in the app.
- The existing in-memory `phones` list on the Mac shows paired-but-offline
  phones from the trust store, so "Forget offline" becomes "Forget phone".

### File sharing

**Control messages (on the existing control connection)**
- Mac → phone: `{"type":"file_offer","id":"<uuid>","files":[{"index":0,"name":"a.pdf","size":123,"mime":"application/pdf"},…]}`.
  The phone auto-accepts from its paired Mac and fetches.
- Either direction: `{"type":"file_cancel","id":…,"index":…}`.

**File connections (new, one per file)**
- Every file moves on its **own new TLS connection** to port 8765, opened by
  the phone (the phone is always the client; this keeps USB and Wi-Fi
  identical). Same mutual-TLS rules as control connections.
- First line is a JSON header, then raw bytes (no base64):
  - Phone → Mac: `{"v":2,"type":"file_push","id":…,"index":…,"name":…,"size":…,"mime":…}` then `size` bytes.
  - Mac → phone: phone sends `{"v":2,"type":"file_fetch","id":…,"index":…}`; Mac answers a header line `{"type":"file_data","size":…}` then the bytes.
  - Receiver ends with `{"type":"file_done","ok":true|false,"message":…}`.
- **Concurrency**: up to **3 files in parallel** per phone (one thread /
  connection each), the rest queued. Large buffers (≥256 KB) on both sides.
  Encryption is hardware AES in TLS; expected throughput is the link's
  (Wi-Fi or USB), not CPU-bound.
- **Integrity**: TLS authenticates every byte; receiver also checks the byte
  count equals `size`. Data is written to `<name>.part` and renamed only on
  success; failure or cancel deletes the part file.

**Safety of received files**
- File names sanitised: basename only, no path separators, no control
  characters, no leading dot, length-limited; collisions become
  `name (1).ext`.
- Mac saves to `~/Downloads/Bounce/` and sets the `com.apple.quarantine`
  attribute, so Gatekeeper checks apps before first run, like a browser
  download.
- Android saves via MediaStore to `Download/Bounce/`. APKs still need the
  user's own install tap; nothing is opened automatically.
- Before accepting, the receiver checks free space ≥ `size`; otherwise
  `file_done ok:false "Not enough space"`.

- The Mac **auto-accepts** files from paired phones, as the phone does from
  its paired Mac (owner agreed: accept automatically from your own devices).
  No offer step for phone → Mac.

**Several Macs**
- A phone may be paired with more than one Mac but stays connected to **one
  at a time**: a paired Mac reachable over USB first, else the last-used
  paired Mac that answers. Share-sheet files go to that Mac. *(Claude's call;
  the owner uses one Mac today.)*

**Entry points**
- Android: share target for `ACTION_SEND` and `ACTION_SEND_MULTIPLE`, any
  MIME type. Sends to the connected paired Mac.
- Mac: Files tab drop zone + "Choose files…" (multi-select), phone picker
  when several phones are connected (defaults to the selected phone filter /
  newest phone, as call-back does). Dropping files on the menu bar icon is a
  nice-to-have.

### UI

Mockups: https://claude.ai/artifact/T4UT4QAykfCH6xg3Mn8J7k

- Mac popover: new **Files** tab (drop zone, transfer list with progress,
  speed, time left, cancel; received rows with Show in Finder), "Pair a
  phone" button, pairing window (QR + 6-digit code + countdown), "File
  received" floating banner (Open / Show in Finder) in the style of the
  existing panels.
- Android: pairing screen (QR deep-link landing + "Pair with code" with the
  code and Pair/Cancel), share-sheet target, progress notification with
  Cancel, "received" notification that opens the file, paired Mac shown with
  "Forget".

### Protocol document

`docs/PROTOCOL.md` is rewritten for v2: TLS requirement, identities and
fingerprints, pairing messages, discovery reply format, file messages and
file connections, and the "Adding a new event" walkthrough updated.

## Constraints

- Android minSdk 26, no third-party runtime deps; macOS 13+, Swift package.
- Both sides must change together (CLAUDE.md protocol rule).
- No automated test suites in the repo; verification is by running both
  apps (and `scripts/simulate_call.py`, which must be updated to speak TLS
  with a test identity or be replaced by an equivalent).

## Left to the builder

- Exact DER/X.509 construction on the Mac, and its file layout.
- Threading model details (executor sizes beyond "3 parallel files").
- Exact visual polish within the mockups' direction.
- How `simulate_call.py` obtains a trusted identity (e.g. a debug-only
  "trust this fingerprint" step) — must not weaken release builds.
