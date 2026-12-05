import AppKit
import Combine
import SwiftUI
import BounceCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = BounceModel()
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var alertPanel: IncomingCallPanel?
    private var notificationPanel: NotificationPanel?
    private var missedPanel: MissedCallPanel?
    private var fileReceivedPanel: FileReceivedPanel?
    private let pairingWindow = PairingWindowController()
    private let ringtone = RingtonePlayer()
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupPopover()
        wireModel()
        model.start()
        updateStatusIcon()
        installLoginItemIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopRinging()
        model.stop()
    }

    // MARK: - Share menu

    /// `bounce-mac://send?p=<path>&p=…` from the share extension. Any app can open this URL, so
    /// the user always confirms (and picks the phone) before anything is sent.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "bounce-mac" && url.host == "send" {
            let paths = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.filter { $0.name == "p" }.compactMap(\.value) ?? []
            confirmShare(paths.map { URL(fileURLWithPath: $0) })
        }
    }

    private func confirmShare(_ urls: [URL]) {
        let files = urls.filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        let phones = model.connectedPhones
        guard !files.isEmpty else {
            alert.messageText = "Nothing to send"
            alert.informativeText = "Bounce can send files, not folders."
            alert.runModal()
            return
        }
        guard !phones.isEmpty else {
            alert.messageText = "No phone connected"
            alert.informativeText = "Open Bounce on your phone, or pair one with Pair a phone."
            alert.runModal()
            return
        }

        let count = files.count == 1 ? "“\(files[0].lastPathComponent)”" : "\(files.count) files"
        alert.messageText = phones.count == 1
            ? "Send \(count) to \(phones[0].name)?"
            : "Send \(count) to which phone?"
        alert.informativeText = "Files arrive in Download/Bounce on the phone."
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")

        var picker: NSPopUpButton?
        if phones.count > 1 {
            let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 26))
            popup.addItems(withTitles: phones.map(\.name))
            if let index = phones.firstIndex(where: { $0.id == model.defaultFilePhoneID }) {
                popup.selectItem(at: index)
            }
            alert.accessoryView = popup
            picker = popup
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let phone = phones[picker?.indexOfSelectedItem ?? 0]
        model.sendFiles(files, to: phone.id)
    }

    /// Writes a LaunchAgent so the menu bar app returns after a restart.
    private func installLoginItemIfNeeded() {
        let bundlePath = Bundle.main.bundlePath
        guard bundlePath.hasSuffix(".app") else { return }

        let fileManager = FileManager.default
        let directory = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let plistURL = directory.appendingPathComponent("me.sharifullah.bounce.plist")

        if let existing = NSDictionary(contentsOf: plistURL) as? [String: Any],
           let arguments = existing["ProgramArguments"] as? [String],
           arguments.last == bundlePath {
            return
        }

        let plist: [String: Any] = [
            "Label": "me.sharifullah.bounce",
            "ProgramArguments": ["/usr/bin/open", bundlePath],
            "RunAtLoad": true,
            "ProcessType": "Interactive"
        ]
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        ) else { return }

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: plistURL, options: .atomic)
            NSLog("Bounce: launch at login installed")
        } catch {
            NSLog("Bounce: launch at login failed: %@", error.localizedDescription)
        }
    }

    // MARK: - Setup

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.image = BrandIcon.menuBarImage(connected: false)
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(togglePopover)
        button.sendAction(on: [.leftMouseUp])
        button.toolTip = "Bounce — waiting for phone"
    }

    private func setupPopover() {
        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 380, height: 520)
        popover.contentViewController = NSHostingController(
            rootView: PopoverView(
                model: model,
                onPair: { [weak self] in self?.showPairing() },
                onQuit: { NSApp.terminate(nil) }
            )
        )
    }

    private func wireModel() {
        model.onRinging = { [weak self] call in
            self?.handleRinging(call)
        }
        model.onCallChanged = { [weak self] call in
            self?.handleCallChanged(call)
        }
        model.onNotification = { [weak self] item in
            self?.handleNotification(item)
        }
        model.onFileReceived = { [weak self] transfer in
            self?.handleFileReceived(transfer)
        }
        model.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.updateStatusIcon()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Status item

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            model.markNotificationsRead()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        if model.activeCall == nil {
            alertPanel?.hide()
            stopRinging()
        }
        let ringing = model.activeCall?.state == .ringing
        if ringing {
            button.image = NSImage(systemSymbolName: "phone.arrow.down.left", accessibilityDescription: "Bounce")
            button.image?.isTemplate = true
        } else {
            button.image = BrandIcon.menuBarImage(connected: model.isConnected)
        }
        let phones = model.connectedPhones
        if ringing, let call = model.activeCall {
            let from = phones.count > 1 ? " on \(call.device ?? "phone")" : ""
            button.toolTip = "Incoming call from \(call.name ?? call.displayNumber)\(from)"
        } else if phones.count > 1 {
            button.toolTip = "Bounce — \(phones.count) phones: " + phones.map(\.name).joined(separator: ", ")
        } else if let device = model.device {
            button.toolTip = "Bounce — \(device.name) via \(device.transport.uppercased())"
        } else {
            button.toolTip = "Bounce — waiting for phone"
        }
    }

    private func showPairing() {
        popover.performClose(nil)
        pairingWindow.show(model: model)
    }

    // MARK: - Call alerts

    private func handleRinging(_ call: CallRecord) {
        NSLog("Bounce: ringing %@ via %@", call.number, call.transport)
        notificationPanel?.hide()
        missedPanel?.hide()
        fileReceivedPanel?.hide()
        updateStatusIcon()
        if alertPanel == nil { alertPanel = IncomingCallPanel() }
        alertPanel?.show(
            call: call,
            device: model.phone(call.phoneID)?.info,
            phoneCount: model.connectedPhones.count,
            onDismiss: { [weak self] in
                self?.alertPanel?.hide()
                self?.stopRinging()
            },
            onCopy: {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(call.number, forType: .string)
            },
            onAnswer: { [weak self] in
                self?.model.answer(call)
            },
            onDecline: { [weak self] in
                self?.model.hangUp(call)
            }
        )
        if model.soundEnabled { ringtone.start() }
    }

    private func handleCallChanged(_ call: CallRecord) {
        NSLog("Bounce: call %@ %@", call.state.rawValue, call.number)
        updateStatusIcon()
        if call.state != .ringing {
            // Another phone may still be ringing: keep alerting for that one.
            if let other = model.ringingCalls.first {
                handleRinging(other)
            } else {
                alertPanel?.hide()
                stopRinging()
            }
        }
        if call.state == .missed {
            showMissedCall(call)
        }
    }

    private func showMissedCall(_ call: CallRecord) {
        if missedPanel == nil { missedPanel = MissedCallPanel() }
        missedPanel?.show(
            call: call,
            onCallBack: { [weak self] in
                self?.missedPanel?.hide()
                self?.model.callBack(call.number, from: call.phoneID)
            },
            onDismiss: { [weak self] in
                self?.missedPanel?.hide()
            }
        )
        if model.soundEnabled {
            NSSound(named: NSSound.Name("Submarine"))?.play()
        }
    }

    private func handleNotification(_ item: AppNotification) {
        NSLog("Bounce: notification %@ — %@", item.app, item.headline)
        if model.activeCall?.state == .ringing { return }
        if notificationPanel == nil { notificationPanel = NotificationPanel() }
        notificationPanel?.show(
            item: item,
            onDismiss: { [weak self] in
                self?.notificationPanel?.hide()
            },
            onCopy: {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                let text = item.title.isEmpty ? item.body : "\(item.title)\n\(item.body)"
                pasteboard.setString(text, forType: .string)
            }
        )
        if model.soundEnabled {
            NSSound(named: NSSound.Name("Pop"))?.play()
        }
    }

    /// Shows the banner only; the file is opened only if the user clicks Open.
    private func handleFileReceived(_ transfer: FileTransfer) {
        guard case .done(let url?) = transfer.state else { return }
        NSLog("Bounce: received %@", url.lastPathComponent)
        if model.activeCall?.state == .ringing { return }
        if fileReceivedPanel == nil { fileReceivedPanel = FileReceivedPanel() }
        let device = model.phones.count > 1 ? model.phone(transfer.phoneID)?.name : nil
        fileReceivedPanel?.show(url: url, transfer: transfer, device: device)
    }

    private func stopRinging() {
        ringtone.stop()
    }
}
