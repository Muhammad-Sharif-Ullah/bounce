<p align="center">
  <img src="docs/media/icon.png" width="120" alt="Bounce app icon">
</p>

<h1 align="center">Bounce</h1>

<p align="center">
  <b>Your Android calls, notifications and files — on your Mac.</b><br>
  One Android app, one Mac menu bar app. USB or Wi-Fi, end-to-end encrypted, no cloud, no account.
</p>

<p align="center">
  <a href="https://github.com/Muhammad-Sharif-Ullah/bounce/releases/latest"><b>Download</b></a> ·
  <a href="#install">Install</a> ·
  <a href="#features">Features</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="docs/PROTOCOL.md">Protocol</a>
</p>

<p align="center">
  <img src="docs/media/bounce-demo.gif" width="860" alt="Bounce demo: pairing, calls, notifications and file sharing between Android and Mac">
  <br><sub>Prefer video? <a href="docs/media/bounce-demo.mp4">Watch the MP4</a>.</sub>
</p>

---

## Features

### 📞 Calls
- **Incoming call alert** on the Mac the moment the phone rings: caller name, photo and number, with a looping ringtone until the call is answered, declined or ends.
- **Answer, decline and hang up** from the Mac without touching the phone.
- **Missed calls** get their own card with one-click **Call back**.
- **Call history** in the menu bar with duration, missed calls and per-row delete.

### 🔔 Notifications
- **App notifications** (WhatsApp, Messenger, Telegram, mail, …) appear as a frosted-glass banner and in the **Apps** tab.
- **Reply inline** to apps that support it, or **Copy** the text.
- Media, ongoing and dialer notifications are skipped, so you only see what matters.

### 📁 File sharing — both directions
- **Phone → Mac:** **Share → Bounce** in any Android app. A *Send to Mac* sheet shows previews, then files land in `~/Downloads/Bounce`.
- **Mac → phone:** drop files on the **Files** tab, or **Share → Bounce** in Finder. Files land in **Download/Bounce** on the phone.
- **Fast:** three transfers run in parallel, each on its own encrypted connection (about 145 MB/s on a Mac over loopback).
- **Safe:** received files are never opened automatically, get the macOS quarantine flag, can't overwrite your files, and a half-finished transfer leaves nothing behind.

### 🔒 Security
- **Mutual TLS** on every connection; each side pins the other's key. A device that hasn't paired is refused before it can send a byte.
- **Pair once:** scan a QR code with the phone's camera, or compare a **6-digit code** on both screens.
- The code is **man-in-the-middle resistant** (commit-then-reveal), and three failed tries close the pairing window.
- **Forget** a phone on the Mac, or a Mac on the phone, at any time.

### 🖥 Mac and 📱 Android
- **Menu bar app** with no Dock icon: connection status (Wi-Fi or USB), battery level, Calls / Apps / Files tabs. Starts at login.
- **Several phones** on one Mac, each with its own colour and filter.
- **CLI listener** (`bounce`) prints events in a terminal, for scripting and headless use.
- **Android service** survives screen-off and reboots, reconnects by itself, and falls back between USB and Wi-Fi.

<p align="center">
  <img src="docs/media/android-main.png" width="230" alt="Android main screen, connected">
  <img src="docs/media/android-pair-code.png" width="230" alt="Android pairing code">
  <img src="docs/media/android-send.png" width="230" alt="Android Send to Mac sheet">
</p>
<p align="center">
  <img src="docs/media/mac-04-incoming-call.png" width="400" alt="Mac incoming call alert">
  <img src="docs/media/mac-06-notification.png" width="400" alt="Mac notification banner">
</p>
<p align="center">
  <img src="docs/media/mac-01-pair-qr.png" width="400" alt="Mac pairing window with QR code">
  <img src="docs/media/mac-07-files.png" width="400" alt="Mac Files tab">
</p>

## Install

Grab both files from the [latest release](https://github.com/Muhammad-Sharif-Ullah/bounce/releases/latest):

| Device | File | How |
| --- | --- | --- |
| Mac (macOS 13+) | `Bounce-x.y.z-macos.zip` | Unzip, move **Bounce.app** to Applications, then right-click → **Open** the first time (the app is ad-hoc signed, not notarized). |
| Android (8.0+) | `Bounce-x.y.z.apk` | Open the APK and allow installs from this source when asked. |

Update **both** together: 2.0 phones and Macs can't talk to 1.x.

### First run

1. **Mac:** Bounce appears in the menu bar. Allow *local network* access if macOS asks.
2. **Phone:** open Bounce, grant the permissions it asks for (Phone, Call log, Contacts for names and photos, Notifications), then tap **Allow background running** and **Open notification access**.
3. **Pair:** on the Mac choose **Pair a phone**. Then either
   - scan the QR code with the phone's **camera app**, and tap **Pair**, or
   - tap **Pair with code** on the phone, check both screens show the **same 6 digits**, and tap **Pair** on both.
4. The phone shows **Connected · Wi-Fi** (or **USB**). Done — it reconnects by itself from now on.

**USB instead of Wi-Fi:** connect the cable with USB debugging on and run `adb reverse tcp:8765 tcp:8765` (or `make usb`). The phone uses USB whenever the tunnel is up.

## How it works

```
        Android phone                                         Mac
 ┌──────────────────────────┐                  ┌──────────────────────────┐
 │ calls · notifications    │  control link    │ BounceServer             │
 │        BounceClient ─────┼─────────────────▶│   → BounceModel          │
 │                          │  mutual TLS,     │   → alerts, menu bar,    │
 │ Share sheet / downloads  │  pinned keys     │     CLI                  │
 │     TransferManager ◀────┼─────────────────▶│ FileTransfer (Files tab) │
 └──────────────────────────┘  file links      └──────────────────────────┘
        USB (adb reverse) or Wi-Fi (UDP discovery) · TCP 8765 · NDJSON v2
```

- **Transport:** the phone is always the client; the Mac listens on TCP **8765**. Over USB, `adb reverse` makes the phone's `127.0.0.1:8765` reach the Mac. Over Wi-Fi, the phone broadcasts on UDP **8766** and the Mac answers with its address and key fingerprint.
- **Encryption:** TLS 1.3 (or TLS 1.2 with ECDHE-ECDSA AEAD suites). Each device has its own P-256 key — the Mac's in a private keychain, the phone's in the Android Keystore — and each pins the other's SHA-256 fingerprint at pairing.
- **Messages:** newline-delimited JSON (`call`, `notification`, `command`, `reply`, `file_offer`, …). Files move on separate connections so a large transfer never delays a call alert.
- Full details, test vectors and how to add a new event: **[docs/PROTOCOL.md](docs/PROTOCOL.md)**.

## Build from source

| Part | Needs |
| --- | --- |
| Mac | macOS 13+, Xcode command line tools (`swift`) |
| Android | JDK 17+, Android SDK (platform 36); set `sdk.dir` in `android/local.properties` or export `ANDROID_HOME` |

```bash
make app        # mac/build/Bounce.app (with the Finder share extension)
make run        # build and open the menu bar app
make listen     # headless CLI listener in the terminal
make apk        # Android debug APK
make install    # build and install on the connected phone
make usb        # install + adb reverse + launch
```

### Tests

```bash
swift test --package-path mac               # 146 tests, incl. end-to-end TLS pairing and file transfer
cd android && ./gradlew testDebugUnitTest   # 107 tests: pairing, pinning, file protocol
```

### Try it without a phone

```bash
make simulate-pair   # pair the simulator: open Pair a phone on the Mac first
make simulate        # fake ringing → answered → ended call
python3 scripts/simulate_call.py --no-answer      # missed call
python3 scripts/simulate_call.py --push file.pdf  # send a file to the Mac
```

On an emulator: `adb emu gsm call 5551234567`, or post a test notification with
`adb shell "cmd notification post -t 'Alice' test 'Hello'"`.

## Project layout

```
android/app/src/main/java/com/bounce/app/
  MainActivity.kt            setup, permissions, paired Macs
  PairActivity.kt            QR and code pairing
  ShareActivity.kt           "Send to Mac" share sheet
  BounceService.kt           foreground service
  BounceClient.kt            pinned TLS client, USB/Wi-Fi failover
  CallMonitor.kt · NotificationRelayService.kt · CallController.kt
  security/                  Identity (Keystore), Tls, pinning, pairing crypto
  files/                     TransferManager, push/fetch protocol, MediaStore saving
mac/
  Sources/BounceCore/        server, model, pairing, trust store, file transfers
  Sources/BounceMenu/        menu bar app, floating panels, pairing window, Files tab
  Sources/bounce/            CLI listener
  Share/                     Finder "Share → Bounce" extension
scripts/simulate_call.py     TLS phone simulator
docs/PROTOCOL.md             wire protocol v2
```

## Troubleshooting

**Phone says "Not paired".** Pair it: **Pair a phone** on the Mac, then scan or use **Pair with code**.

**Phone says the Mac "no longer recognises this phone".** The Mac forgot it (or was reinstalled). Tap **Forget** on the phone and pair again.

**Phone never connects over USB.** Check `adb devices`, then re-run `adb reverse tcp:8765 tcp:8765` — the tunnel must be recreated after reconnecting the cable.

**Wi-Fi discovery fails.** Some routers block broadcast or isolate clients. Enter the Mac's IP (`ipconfig getifaddr en0`) in the Android app as a fallback; it's still pinned to your paired Mac.

**Bounce isn't in the Mac's Share menu.** Turn it on in **System Settings → General → Login Items & Extensions → Sharing**, or relaunch Finder.

**Caller number is empty.** Grant **Call logs** in Settings → Apps → Bounce → Permissions. Some carriers withhold numbers.

**The phone kills Bounce.** Tap **Allow background running**. On OPPO, Realme, Xiaomi and vivo also allow it under **Battery → App launch / Background activity**.

**No app notifications.** Grant notification access in the Android app. Some apps (banking, private chats) hide message text on purpose.

**Answer / hang up does nothing.** Grant **Phone** and **Call phone**. Some vendors only allow call control from their own dialer.

## Limitations

- Replies work only for apps that publish a reply action (WhatsApp, Messenger, Telegram, Signal, most SMS apps).
- Notification content depends on what each app publishes.
- SMS isn't read directly; message notifications are mirrored instead.
- Folders can't be sent — send the files inside, or zip the folder.
- The Mac app is ad-hoc signed and not notarized.

## License

MIT © 2026 Muhammad Sharif Ullah — see [LICENSE](LICENSE).

You may use, modify and redistribute this project, including commercially. Keep the copyright notice with any copy or substantial portion of the code.
