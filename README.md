# DroidBridge

See incoming Android calls and app notifications on your Mac. One Android
app, one Mac menu bar app, both USB and Wi-Fi, no cloud.

```
Android phone  ──USB (adb reverse) or Wi-Fi (auto-discovery)──▶  Mac
   call state                                                      menu bar alert
                                                                   call history
                                                                   terminal (CLI)
```

## What you get

- **Starts with your Mac** — the menu bar app installs a login item on first
  launch, and the Android service returns after a reboot.
- **Live call alert** — floating red card on the Mac with the caller number
  the moment the phone rings, plus a loud looping ringtone that keeps
  going until the call is answered, declined or ends.
- **App notifications** — WhatsApp, Messenger, mail and other apps appear as
  a floating banner and in the Apps tab, with sender, message text and time.
  Tap a row to expand the full message; WhatsApp-style apps get an inline
  reply box.
- **Answer, decline, hang up** — from the alert card or the popover, without
  touching the phone.
- **Missed calls** — amber card with one-tap **Call back**, plus a Call back
  action on every call row.
- **Per-item cleanup** — right-click any call or notification to delete just
  that entry, or use Clear to remove them all.
- **Menu bar app** — connection status, device, transport (USB/Wi-Fi),
  call history with duration and missed calls.
- **CLI listener** — `droidbridge` prints call events in any terminal, useful
  for scripting and headless setups.
- **USB and Wi-Fi** — USB uses `adb reverse`, Wi-Fi uses UDP discovery, no
  manual IP needed. The phone reconnects automatically.

## Requirements

| Part | Needs |
| --- | --- |
| Mac | macOS 13+, Xcode command line tools (`swift`) |
| Phone | Android 8.0+ (API 26), USB debugging or same Wi-Fi |
| Build | JDK 17+, Android SDK (platform 36) |

If your Android SDK is not at `~/Library/Android/sdk`, edit
`android/local.properties` (`sdk.dir=/path/to/sdk`) or export `ANDROID_HOME`.

## Quick start

### 1. Build and start the Mac listener

```bash
make app          # builds mac/build/DroidBridge.app
open mac/build/DroidBridge.app
```

The phone icon appears in the menu bar. It has no Dock icon; quit it from the
popover. Or use the terminal version:

```bash
make listen
```

### 2. Install the Android app

```bash
make usb          # build APK, install, set up USB reverse, open app
```

Or manually:

```bash
make install
adb reverse tcp:8765 tcp:8765
```

Open **DroidBridge** on the phone and tap **Start bridge**. Grant phone
permissions when asked (call state + call log are needed to read the number).

Grant **Contacts** too if you want caller names and photos. Without it calls
still work; the Mac shows the number and a generic avatar. Notification cards
use the app icon, or the sender's avatar when the app provides one.

Tap **Allow background running** so Android keeps the Wi-Fi link alive while
the screen is off. The bridge runs as a `connectedDevice` foreground service
(no 6-hour limit), holds a partial wake lock and a low-latency Wi-Fi lock, and
a 15-minute watchdog restarts it if the vendor kills it. The service also
starts by itself after a reboot or an app update.

For app notifications, tap **Open notification access** in the app and allow
DroidBridge under **Settings → Notifications → Device & app notifications**
(names differ slightly by vendor). The card turns green when it is on.

### 3. Call the phone

Incoming calls appear immediately:

- floating alert on the Mac, top right
- red phone icon in the menu bar
- entry in **Recent calls**

### Wi-Fi instead of USB

1. Phone and Mac on the same network.
2. Start the Mac listener.
3. Start the bridge on the phone. It broadcasts `DROIDBRIDGE?` on UDP 8766,
   the Mac answers, and the app connects over TCP 8765.

No IP typing. If the network blocks broadcast, enter the Mac's IP in the
Android app and tap **Start bridge** again.

## Test without a phone

With the Mac listener running:

```bash
make simulate
```

Sends a fake ringing → answered → ended call to `127.0.0.1:8765`. Use
`python3 scripts/simulate_call.py --no-answer` for a missed call.

On an emulator you can also trigger a real telephony event:

```bash
adb emu gsm call 5551234567
adb emu gsm cancel 5551234567
```

And a fake app notification:

```bash
adb shell "cmd notification post -t 'Alice' test 'Hello from WhatsApp'"
```

## Project layout

```
android/                 Kotlin app (no third-party runtime deps)
  app/src/main/java/com/droidbridge/app/
    MainActivity.kt      setup UI, permissions, status, log
    BridgeService.kt     foreground service, notification
    BridgeClient.kt      TCP NDJSON client, USB/Wi-Fi failover
    CallMonitor.kt       PhoneStateListener → call events
    NotificationRelayService.kt   mirrors app notifications
    Discovery.kt         UDP broadcast discovery
    CallEvent.kt         protocol payloads
    NotificationEvent.kt
mac/                     Swift package (SwiftUI + AppKit + Network)
  Sources/DroidBridgeCore/
    BridgeServer.swift   TCP listener, NDJSON framing
    DiscoveryResponder.swift
    BridgeModel.swift    observable state, call history
  Sources/DroidBridgeMenu/   menu bar app + floating alert
  Sources/droidbridge/       CLI listener
scripts/simulate_call.py
docs/PROTOCOL.md
```

## Troubleshooting

**Phone never connects over USB.** Check `adb devices`, then re-run
`adb reverse tcp:8765 tcp:8765`. The reverse tunnel must be recreated after
reconnecting the cable.

**Wi-Fi discovery fails.** Some routers block broadcast or isolate clients.
Enter the Mac's IP (`ipconfig getifaddr en0`) in the Android app.

**Caller number is empty.** Android 10+ hides the number without the call log
permission. Grant **Call logs** in system settings → Apps → DroidBridge →
Permissions. Some carriers also withhold the number.

**macOS asks about local network access.** Allow it. The listener needs
incoming connections from the phone.

**Phone kills the bridge.** Disable battery optimization for DroidBridge
(the **Allow background running** button does this). The foreground service
notification should stay visible.

**Connection drops when the screen turns off.** The bridge holds a partial
wake lock and a high-performance Wi-Fi lock. If it still drops, the vendor
battery manager is overriding them: allow DroidBridge under
**Battery → App launch / Background activity** (OPPO, Realme, Xiaomi, vivo),
or lock the app in the recent-apps screen.

**No app notifications on the Mac.** Check the green status in the Android
app. If it says Off, grant notification access. Some apps (banking, private
mode chats) deliberately hide notification text; only the title is mirrored.
Ongoing and media notifications are skipped by design.

**Duplicate missed-call banners.** The phone's dialer notifications are
filtered out because calls already come through the call channel.

**Answer / hang up does nothing.** Grant **Phone** and **Call phone**
permissions in the Android app. Android 10+ also blocks call control for
apps that are not the default dialer on some vendors; the Mac then shows the
error the phone returned.

**Call back opens the dialer instead of calling.** The system refused
`ACTION_CALL`. Either grant **Call phone** or tap the call button on the
phone — the number is already filled in.

## Limitations

- Answer/hang-up needs `ANSWER_PHONE_CALLS`; call back needs `CALL_PHONE`.
  Some vendors (Xiaomi, Samsung) additionally restrict call control to their
  own dialer, in which case DroidBridge opens the dialer instead.
- Replies only work for apps that publish a `RemoteInput` action (WhatsApp,
  Messenger, Telegram, Signal, most SMS apps). Others show a clear error.
- Notification content depends on what the app publishes. Apps that hide
  message previews show only their title.
- SMS is not read directly; message notifications are mirrored instead.
- Traffic is plain TCP on your local network. Use USB if you do not trust the
  Wi-Fi network.

## License

MIT © 2026 Muhammad Sharif Ullah — see [LICENSE](LICENSE).

You may use, modify and redistribute this project, including commercially.
Keep the copyright notice with any copy or substantial portion of the code.
