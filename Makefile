SHELL := /bin/bash
PACKAGE := mac
APP := mac/build/DroidBridge.app
APK := android/app/build/outputs/apk/debug/app-debug.apk

.PHONY: all app cli run listen apk install usb wifi simulate clean

all: app apk

## macOS menu bar app
app:
	./mac/build-app.sh

## Headless listener in the terminal
cli:
	swift build --package-path $(PACKAGE) -c release

run: app
	open $(APP)

listen: cli
	mac/.build/release/droidbridge

## Android
apk:
	cd android && ./gradlew assembleDebug

install: apk
	adb install -r $(APK)

## USB: forward the Mac's listener into the phone's localhost
usb: install
	adb reverse tcp:8765 tcp:8765
	adb shell am start -n com.droidbridge.app/.MainActivity
	@echo "USB ready. Start the bridge in the app if it is not running."

## Wi-Fi needs no command: same network, app auto-discovers the Mac.
wifi: install
	@echo "Install done. Keep phone and Mac on the same Wi-Fi and open DroidBridge."

## Demo without a phone
simulate:
	python3 scripts/simulate_call.py

clean:
	rm -rf mac/.build mac/build android/app/build android/.gradle
