# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Bounce mirrors Android call events and app notifications to a Mac, over USB (`adb reverse`) or Wi-Fi, with no cloud. Two independent codebases share one wire protocol:

- `android/` — Kotlin app, no third-party runtime deps (Gradle, JDK 17+, compileSdk 36, minSdk 26).
- `mac/` — Swift package (macOS 13+): `BounceCore` library, `BounceMenu` menu bar app (SwiftUI + AppKit), `bounce` CLI listener.

## Git rules

- Never add Claude (or any AI) as a co-author in commits: no `Co-Authored-By: Claude ...` trailer, ever.
- Never add "Generated with Claude Code" or similar attribution lines to commit messages or PR descriptions.

## Commands

```bash
make app        # build mac/build/Bounce.app (mac/build-app.sh: swift build + bundle + ad-hoc codesign)
make run        # build and open the menu bar app
make listen     # build and run the headless CLI listener
make apk        # cd android && ./gradlew assembleDebug
make install    # apk + adb install -r
make usb        # install + adb reverse tcp:8765 tcp:8765 + launch app
make simulate   # python3 scripts/simulate_call.py → fake call to 127.0.0.1:8765
make clean
```

- Missed-call simulation: `python3 scripts/simulate_call.py --no-answer`.
- Emulator events: `adb emu gsm call <num>` / `adb emu gsm cancel <num>`; notifications via `adb shell "cmd notification post -t 'Alice' test 'Hello'"`.
- Mac-only build: `swift build --package-path mac`.
- Tests: `swift test --package-path mac` (includes the simulator end-to-end tests, `SimulatorEndToEndTests` / `SimulatorFileTransferTests`, which pair and send through a real mutual-TLS listener on a free loopback port, driving `scripts/simulate_call.py`) and `cd android && ./gradlew testDebugUnitTest` (JVM tests, including file transfer against a fake Mac). Beyond that, verify with `make simulate` against a running listener or with a real device/emulator.
- The listener only accepts paired phones: the first time, run `make simulate-pair` while **Pair a phone** is open on the Mac, then `make simulate` works.
- Android SDK path: `android/local.properties` (`sdk.dir=`) or `ANDROID_HOME`.

## Architecture

**Protocol (`docs/PROTOCOL.md` is the source of truth).** Newline-delimited JSON over mutual TLS (certificate pinning) on TCP port 8765; the phone is always the client, the Mac always listens (multiple phones allowed, one shared history). Every message has `v` (currently 2; any other `v` closes the connection), `type`, optional `ts`. Types: `hello`, `call` (states `ringing`/`answered`/`ended`/`missed`, optional `name` + base64 PNG `photo`), `notification` (with app `icon`), `command` and `reply` (Mac → phone), `result` (phone → Mac), `ping`/`pong`, plus pairing (`pair`, `pair_code`, `pair_nonce`, `pair_confirm`, `paired`) and file transfer (`file_offer`, `file_push`, `file_fetch`, `file_data`, `file_done`, `file_cancel`). Phones are paired by QR code or a commit-then-reveal 6-digit code; untrusted connections may only send pairing messages. File bytes travel on separate pinned TLS connections, not the control connection. Any protocol change must be made on both sides — Android `CallEvent.kt`/`NotificationEvent.kt` and Mac `BounceMessage.swift` — and in `PROTOCOL.md` (which includes an "Adding a new event" walkthrough).

**Transport.** USB: `adb reverse` makes the phone's `127.0.0.1:8765` reach the Mac; the Mac labels loopback peers as `usb` (TLS and pinning still apply). Wi-Fi: phone broadcasts `BOUNCE?` on UDP 8766, Mac's `DiscoveryResponder` replies `BOUNCE:8765:<fingerprint prefix>`, phone connects over pinned TLS. A manual Mac IP in the Android app is the fallback. `BounceClient.kt` handles USB/Wi-Fi failover and reconnects.

**Android flow.** `BounceService` is a `connectedDevice` foreground service holding a partial wake lock + low-latency Wi-Fi lock; it owns `BounceClient`. `CallMonitor` (PhoneStateListener) produces call events, enriched by `ContactLookup`; `NotificationRelayService` (NotificationListenerService) mirrors notifications, skipping ongoing/media and the dialer's own missed-call notifications (calls come through the call channel). `CallController` executes Mac commands (answer/decline/hang up/call back) and `RemoteInput` replies. `WatchdogReceiver` (15-min) and `BootReceiver` restart the service. `BounceState` / `Prefs` hold shared state and settings; `MainActivity` is setup UI and permissions.

**Mac flow.** `BounceServer` (Network.framework) accepts connections and frames NDJSON → `BounceModel` (observable state, call history, notifications) → consumed by the menu bar UI (`Views.swift`, floating `IncomingCallPanel`/`MissedCallPanel`/`NotificationPanel`, looping `RingtonePlayer`) or printed by the CLI. The menu app has no Dock icon (`Info.plist`) and registers itself as a login item on first launch.
