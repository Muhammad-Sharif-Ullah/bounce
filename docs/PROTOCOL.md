# Bounce protocol

Newline-delimited JSON over TCP, one object per line, UTF-8. Default port
**8765**. Discovery uses UDP **8766**.

The phone is always the client. The Mac listens. Multiple phones can connect
at once; the Mac keeps one history.

## Discovery (Wi-Fi)

1. Phone broadcasts `BOUNCE?` to `255.255.255.255:8766` and to the subnet
   broadcast address.
2. Mac replies `BOUNCE:8765` from its own address.
3. Phone connects to that address on the advertised port.

USB skips discovery: `adb reverse tcp:8765 tcp:8765` makes the phone's
`127.0.0.1:8765` reach the Mac's listener. The Mac sees a loopback peer and
labels the transport `usb`.

## Messages

Common fields: `v` (protocol version, currently `1`), `type`, `ts` (Unix
seconds, optional).

### hello (phone → Mac, once per connection)

```json
{"v":1,"type":"hello","device":"Google Pixel 9a","android":"15","transport":"usb","deviceId":"9774d56d682e549c","battery":82,"charging":false,"ts":1796288690.2}
```

`transport` is `usb` or `wifi`.

`deviceId` (optional) is a stable per-phone id (Android's `ANDROID_ID`). The
Mac uses it to tell several connected phones apart and to send commands only
to the phone an event came from. Without it the Mac falls back to `device`.

`battery` (0–100) and `charging` are optional.

### battery (phone → Mac)

```json
{"v":1,"type":"battery","battery":81,"charging":true,"ts":1796288750.0}
```

Sent whenever the level or charging state changes.

### call (phone → Mac)

```json
{"v":1,"type":"call","state":"ringing","number":"+15550109999","name":"Alice Cooper","photo":"iVBORw0KGgo…","ts":1796288690.5}
{"v":1,"type":"call","state":"answered","number":"+15550109999","ts":1796288693.5}
{"v":1,"type":"call","state":"ended","number":"+15550109999","ts":1796288697.5,"durationSec":4}
{"v":1,"type":"call","state":"missed","number":"+15550109999","ts":1796288690.5}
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
{"v":1,"type":"notification","app":"WhatsApp","package":"com.whatsapp","title":"Alice","body":"Dinner at 8?","key":"0|com.whatsapp|123|null|10001","icon":"iVBORw0KGgo…","ts":1796288690.5}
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
{"v":1,"type":"command","action":"answer"}
{"v":1,"type":"command","action":"hangup"}
{"v":1,"type":"command","number":"+15550001111","action":"dial"}
```

- `answer` — accepts the ringing call (`TelecomManager.acceptRingingCall`).
- `hangup` — ends the current or ringing call (`TelecomManager.endCall`).
- `dial` — places an outgoing call; falls back to opening the dialer when the
  system blocks `ACTION_CALL`.

### reply (Mac → phone)

```json
{"v":1,"type":"reply","key":"0|com.whatsapp|123|null|10001","text":"On my way"}
```

The phone resolves `key` against its active notifications and sends `text`
through the app's own `RemoteInput` reply action. Apps without one return an
error result.

### result (phone → Mac)

```json
{"v":1,"type":"result","action":"dial","ok":true}
{"v":1,"type":"result","action":"reply","ok":false,"message":"This app does not allow replies"}
```

Emitted for every `command` and `reply`. `action` echoes the request; `ok` is
false with a human-readable `message` when the phone refused or failed.

### ping / pong

Either side may send `{"type":"ping","ts":...}`. The receiver answers
`{"type":"pong","ts":...}`. The phone pings every 15 s to detect dead links.

## Adding a new event (example: SMS)

1. Android: send
   `{"v":1,"type":"sms","from":"+1...","body":"...","ts":...}`.
2. Mac: add a `case "sms"` in `BounceModel.ingest` and store it.

Notifications already cover most messaging apps, so a dedicated SMS event is
only needed if you want messages without notifications.

Unknown types are ignored, so old clients stay compatible.
