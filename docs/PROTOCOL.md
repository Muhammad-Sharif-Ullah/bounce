# Bounce protocol (v2)

Newline-delimited JSON over **mutual TLS** on TCP port **8765**, one object per
line, UTF-8. Discovery uses UDP **8766**. Every message carries `"v":2`; a
message with any other `v` closes the connection. A line is at most
**256 KiB**; a longer one closes the connection.

The phone is always the client. The Mac listens. Multiple phones can connect
at once; the Mac keeps one history.

## Transport security

- TLS 1.3 where both sides support it. On Android API 26-28 the phone uses
  TLS 1.2 with only `TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256`,
  `TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384` and
  `TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256`. Nothing older.
- Each side has a self-signed ECDSA certificate. The Mac always requires a
  client certificate. Neither side validates a CA chain; each pins instead.
- **Fingerprint** = SHA-256 of the certificate DER (32 bytes). Encodings:
  lowercase hex in stored files, base64url without padding in the QR code and
  protocol fields, and the first 16 hex characters in the discovery reply.
- The phone pins the Mac's fingerprint, learned at pairing. The Mac accepts
  only phones whose fingerprint it has stored. Anyone else may complete the
  handshake but is an *untrusted connection*.
- **Untrusted connections** may send only `pair`, `pair_nonce` and
  `pair_confirm`, and only while a pairing window is open. Anything else
  closes them, as does a lifetime over **120 s**.
- **No pairing window open:** the Mac's TLS certificate check refuses every
  certificate it has not stored, so an unknown phone cannot even finish the
  handshake. With TLS 1.3 the client's handshake may still report success,
  and the phone sees the connection close at once instead. A paired phone the
  Mac has forgotten sees the same thing; after two such refusals in a row from
  a Mac whose certificate matched, the phone says "<Mac> no longer recognises
  this phone — forget it and pair again".
- base64url is the URL-safe alphabet with no `=` padding. Where it is strict
  (`commit`, `nonce`) the length is fixed (22 characters for a 16-byte nonce,
  43 for a 32-byte commit) and non-canonical encodings are rejected.

## Discovery (Wi-Fi)

1. Phone broadcasts `BOUNCE?` to `255.255.255.255:8766` and to the subnet
   broadcast address.
2. Mac replies `BOUNCE:8765:<prefix>`, where `<prefix>` is the first 16 hex
   characters of its certificate fingerprint.
3. Phone connects over TLS to that address on **its own configured port**
   (8765 unless changed in the app; the port in the reply is ignored) and
   checks the full pinned fingerprint.

USB skips discovery: `adb reverse tcp:8765 tcp:8765` makes the phone's
`127.0.0.1:8765` reach the Mac's listener. The Mac sees a loopback peer and
labels the transport `usb`. TLS and pinning still apply.

## Pairing

The Mac opens a pairing window for **120 s** ("Pair a phone"). The messages
below are sent on an untrusted connection. On success the Mac stores the
phone's fingerprint, replies `paired`, and closes the other pairing
connections. The phone then reconnects as a trusted client and sends `hello`.

### QR pairing

The Mac shows a QR code containing

```
bounce://pair?v=2&n=<name>&h=<ip1,ip2>&p=8765&fp=<b64url>&s=<b64url>
```

| Param | Meaning |
|-------|---------|
| `v`   | `2` |
| `n`   | Mac name, percent-encoded |
| `h`   | comma-separated hosts: private IPv4 addresses only (10/8, 172.16/12, 192.168/16), de-duplicated, at most 8 |
| `p`   | TCP port |
| `fp`  | Mac certificate fingerprint, base64url (43 characters) |
| `s`   | secret `S`, 16 random bytes, base64url (22 characters), single-use |

The phone keeps only private or link-local address literals from `h` (VPN,
public and loopback addresses and host names are never contacted) and refuses
the code if none remain. QR pairing never tries USB loopback either: with
`adb reverse` off, any app on the phone can listen on `127.0.0.1:8765` and
open a `bounce://pair` link carrying its own fingerprint. (Code pairing may
use loopback, because there the user compares a code.) A Mac with no private
IPv4 address shows no QR code and points to code pairing instead.

The phone asks the user "Pair with <name>?" **before** connecting. It then
connects, checks the certificate against `fp`, and sends

```json
{"v":2,"type":"pair","mode":"qr","proof":"<b64url>","device":"Google Pixel 9a","deviceId":"9774d56d682e549c"}
```

`proof` = HMAC-SHA256(key `S`, macFp || phoneFp), base64url. The Mac accepts
it once, while the window is open; a wrong proof does not burn `S`. It
answers `{"v":2,"type":"paired","ok":true,"name":"<Mac name>"}`.

### Code pairing (commit-then-reveal)

For when the camera is not an option. Both screens show a 6-digit code to
compare.

1. Phone, with a fresh 16-byte random `Np`:
   `{"v":2,"type":"pair","mode":"code","commit":"<b64url SHA-256(Np)>","device":...,"deviceId":...}`
2. Mac, with a fresh 16-byte random `Nm`:
   `{"v":2,"type":"pair_code","nonce":"<b64url Nm>"}`
3. Phone reveals: `{"v":2,"type":"pair_nonce","nonce":"<b64url Np>"}`. The
   Mac checks that SHA-256(Np) equals `commit` (constant time). **Only after a
   valid reveal** does the Mac show the code.
4. Each side shows the code and the user confirms on both:
   `{"v":2,"type":"pair_confirm","ok":true}` (`ok:false` cancels).
5. When both have confirmed, the Mac replies
   `{"v":2,"type":"paired","ok":true,"name":"<Mac name>"}`. On any failure it
   sends `{"v":2,"type":"paired","ok":false,"message":"..."}` and closes.

```
code = (BE UInt32 of the first 4 bytes of
        SHA-256("bounce-pair-v2" || macFp || phoneFp || Np || Nm)) mod 1000000,
       written as 6 digits, zero-padded
```

**Why the nonces.** The code binds both certificate fingerprints, so a man in
the middle who relays the TLS sessions with its own certificates produces
different fingerprints on each side, and the two codes differ. With only 6
digits, though, a MITM could keep generating certificates until the codes
happen to match. Committing to `Np` before `Nm` exists, and sending `Nm` only
after both identities are fixed, removes that grinding: the MITM cannot pick
its certificate to fit nonces it has not seen.

A pairing window allows at most **3 failed code attempts** (an attempt that
got `pair_code` and ended without success); the third closes the window, so a
MITM's chance per window is about 3 x 10^-6.

One code pairing runs at a time, from its `pair` on. If another connection
sends `pair` (code mode) meanwhile, the Mac refuses it **and** aborts the
attempt in progress (which counts as a failed attempt); both phones get
`paired ok:false` with "Another device is pairing with this Mac. Don't approve
any code on the Mac; try again.", and the Mac warns "Two phones tried to pair
at once — try again".

### Test vectors (shared by both test suites)

| Input | Value |
|-------|-------|
| macFp | bytes `0x00..0x1f` |
| phoneFp | bytes `0x20..0x3f` |
| S | 16 x `0x11` |
| proof (hex) | `9859f4fb7354b7e5ea3de4c7444b43e6a3738389052995c3d7c4bef956d39282` |
| b64url(macFp) | `AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8` |
| b64url(S) | `EREREREREREREREREREREQ` |
| first 16 hex of macFp | `0001020304050607` |
| code(macFp = 32 x `0x01`, phoneFp = 32 x `0x02`, Np = 16 x `0x03`, Nm = 16 x `0x04`) | `809176` |
| commit(Np = 16 x `0x03`) | `Y5n22GOwj0ZSs0LC4TULTAHikTMtnYTYS1db9ycol9I` |

## Messages

Common fields: `v` (protocol version, `2`), `type`, `ts` (Unix seconds,
optional). The messages below travel on a trusted connection.

### hello (phone → Mac, once per connection)

```json
{"v":2,"type":"hello","device":"Google Pixel 9a","android":"15","transport":"usb","deviceId":"9774d56d682e549c","battery":82,"charging":false,"ts":1796288690.2}
```

`transport` is `usb` or `wifi`.

`deviceId` (optional) is a stable per-phone id (Android's `ANDROID_ID`). The
Mac uses it to tell several connected phones apart and to send commands only
to the phone an event came from. Without it the Mac falls back to `device`.
The `deviceId` stored at pairing wins over the one claimed here.

`battery` (0–100) and `charging` are optional.

### battery (phone → Mac)

```json
{"v":2,"type":"battery","battery":81,"charging":true,"ts":1796288750.0}
```

Sent whenever the level or charging state changes.

### call (phone → Mac)

```json
{"v":2,"type":"call","state":"ringing","number":"+15550109999","name":"Alice Cooper","photo":"iVBORw0KGgo…","ts":1796288690.5}
{"v":2,"type":"call","state":"answered","number":"+15550109999","ts":1796288693.5}
{"v":2,"type":"call","state":"ended","number":"+15550109999","ts":1796288697.5,"durationSec":4}
{"v":2,"type":"call","state":"missed","number":"+15550109999","ts":1796288690.5}
```

- `ringing` — incoming call started.
- `answered` — call was picked up.
- `ended` — call finished; `durationSec` is talk time.
- `missed` — rang but was never answered.

`number` may be empty when the carrier or OS withholds it.

Optional `name` and `photo` fields carry the contact name and a small
base64 PNG contact photo. The phone includes them only when the user has
granted `READ_CONTACTS` and a matching contact exists. The Mac falls back
to the phone number and a generic avatar.

### notification (phone → Mac)

```json
{"v":2,"type":"notification","app":"WhatsApp","package":"com.whatsapp","title":"Alice","body":"Dinner at 8?","key":"0|com.whatsapp|123|null|10001","icon":"iVBORw0KGgo…","ts":1796288690.5}
```

`app` is the user-visible app name, `title`/`body` come from the Android
notification, `key` is the StatusBarNotification key (used for dedupe and
for replies), and `canReply` is true when the notification exposes a
`RemoteInput` reply action. `icon` is an optional small base64 PNG: the
notification's large icon (usually the sender avatar) when present,
otherwise the small icon or app icon. Ongoing, group-summary, media and
dialer notifications are not sent.

### command (Mac → phone)

```json
{"v":2,"type":"command","action":"answer"}
{"v":2,"type":"command","action":"hangup"}
{"v":2,"type":"command","number":"+15550001111","action":"dial"}
```

- `answer` — accepts the ringing call (`TelecomManager.acceptRingingCall`).
- `hangup` — ends the current or ringing call (`TelecomManager.endCall`).
- `dial` — places an outgoing call; falls back to opening the dialer when the
  system blocks `ACTION_CALL`.

### reply (Mac → phone)

```json
{"v":2,"type":"reply","key":"0|com.whatsapp|123|null|10001","text":"On my way"}
```

The phone resolves `key` against its active notifications and sends `text`
through the app's own `RemoteInput` reply action. Apps without one return an
error result.

### result (phone → Mac)

```json
{"v":2,"type":"result","action":"dial","ok":true}
{"v":2,"type":"result","action":"reply","ok":false,"message":"This app does not allow replies"}
```

Emitted for every `command` and `reply`. `action` echoes the request; `ok` is
false with a human-readable `message` when the phone refused or failed.

### ping / pong

Only the phone sends `{"v":2,"type":"ping","ts":...}`: right after `hello`,
then every 15 s to detect dead links. The Mac answers each with
`{"v":2,"type":"pong","ts":...}` and never pings.

## Files

Control messages travel on the trusted control connection; the file bytes
travel on separate connections.

### Control messages

```json
{"v":2,"type":"file_offer","id":"6f1c...","files":[{"index":0,"name":"photo.jpg","size":2048000,"mime":"image/jpeg"}]}
{"v":2,"type":"file_cancel","id":"6f1c..."}
{"v":2,"type":"file_cancel","id":"6f1c...","index":0}
```

- `file_offer` (Mac → phone) offers files for the phone to fetch. `id` is the
  offer id (at most 128 UTF-8 bytes); each file has an `index`, `name`, `size`
  and optional `mime`.
- `file_cancel` (either direction) cancels a whole offer (`{id}`) or one file
  (`{id, index}`).

An offer is single-use, expires after **10 minutes**, and is bound to the
phone (certificate fingerprint) it was offered to; a fetch from another phone
is refused.

### File connections

Each file moves on its own new TLS connection, pinned and authenticated like
the control connection. Its **first line** is a header, followed by exactly
`size` raw bytes (no framing). A phone may hold at most **8** concurrent file
connections; a connection that moves no bytes for **60 s** is dropped.

Phone → Mac (push):

```json
{"v":2,"type":"file_push","id":"<transfer id>","index":0,"name":"photo.jpg","size":2048000,"mime":"image/jpeg"}
```

then `size` bytes; the Mac answers `{"v":2,"type":"file_done","ok":true}` once
the file is saved. The Mac cancels a push by closing the file connection;
then, if the transfer really ended cancelled (it had not finished first), it
sends `{"v":2,"type":"file_cancel","id":...,"index":...}` on the control
connection so the phone can tell a cancel from a network failure. A fetch the
Mac cancels is reported the same way.

Mac → phone (fetch):

```json
{"v":2,"type":"file_fetch","id":"<offer id>","index":0}
```

The Mac answers `{"v":2,"type":"file_data","size":2048000}` then `size`
bytes, and the phone ends with `{"v":2,"type":"file_done","ok":true}`.
`file_data.size` is authoritative.

Refusals and failures:

- A refusal is sent as `{"v":2,"type":"file_done","ok":false,"message":"..."}`
  before any data. On a fetch, the first line the phone reads may be
  `file_done` instead of `file_data`. `message` is optional free text.
- Once `file_data` has been sent, failures close the connection without a
  `file_done`: such a line would be indistinguishable from file bytes.

The Mac writes to a hidden part file, renames it, and sets the
`com.apple.quarantine` extended attribute. Android saves through MediaStore to
`Download/Bounce`. Neither side opens a received file automatically.

## Adding a new event (example: SMS)

1. Android: send `{"v":2,"type":"sms","from":"+1...","body":"...","ts":...}`
   on the trusted TLS connection (`BounceClient`), with a model class next to
   `CallEvent.kt` / `NotificationEvent.kt`. Always set `"v":2`.
2. Mac: add the fields to `BounceMessage.swift` and a `case "sms"` in
   `BounceModel.ingest`, and store it. Only trusted connections reach
   `ingest`; untrusted ones may send pairing messages only.
3. Document it here.

Notifications already cover most messaging apps, so a dedicated SMS event is
only needed if you want messages without notifications.

Unknown types on a trusted connection are ignored, so old clients stay
compatible. A `v` other than 2 closes the connection.
