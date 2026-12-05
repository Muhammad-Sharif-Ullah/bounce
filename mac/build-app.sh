#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${CONFIG:-release}"
APP="build/Bounce.app"

swift build -c "$CONFIG"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/BounceMenu" "$APP/Contents/MacOS/Bounce"
cp "Resources/Info.plist" "$APP/Contents/Info.plist"
cp "Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "Resources/Ringtone.mp3" "$APP/Contents/Resources/Ringtone.mp3"

# Share-menu extension ("Share → Bounce" in Finder and other apps).
APPEX="$APP/Contents/PlugIns/BounceShare.appex"
mkdir -p "$APPEX/Contents/MacOS"
cp "Share/Info.plist" "$APPEX/Contents/Info.plist"
swiftc -O -module-name BounceShare -target "$(uname -m)-apple-macos13.0" \
    -framework AppKit -Xlinker -e -Xlinker _NSExtensionMain \
    -o "$APPEX/Contents/MacOS/BounceShare" Share/ShareViewController.swift
codesign --force --sign - --entitlements Share/Share.entitlements "$APPEX"

codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "Built $APP"
echo "Run it with: open $APP"
