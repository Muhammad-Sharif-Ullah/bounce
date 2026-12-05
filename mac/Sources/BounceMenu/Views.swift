import SwiftUI
import Combine
import BounceCore

private enum Theme {
    static let green = Color(red: 0.29, green: 0.85, blue: 0.51)
    static let red = Color(red: 0.94, green: 0.27, blue: 0.33)
    static let amber = Color(red: 0.98, green: 0.72, blue: 0.25)
    static let blue = Color(red: 0.42, green: 0.68, blue: 1.0)
    static let card = Color(nsColor: .controlBackgroundColor)
}

/// Fixed colour per phone, so the same phone looks the same everywhere.
enum PhonePalette {
    static let colors: [Color] = [
        Color(red: 0.29, green: 0.85, blue: 0.51),
        Color(red: 0.42, green: 0.68, blue: 1.0),
        Color(red: 0.74, green: 0.52, blue: 0.98),
        Color(red: 0.98, green: 0.62, blue: 0.30),
        Color(red: 0.96, green: 0.45, blue: 0.68),
        Color(red: 0.30, green: 0.82, blue: 0.86)
    ]
    static func color(_ index: Int) -> Color { colors[index % colors.count] }
}

/// Small coloured "● Pixel 9a" tag naming the phone an item came from.
struct PhoneTag: View {
    let name: String
    let color: Color
    var onDark = false

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(name)
                .font(.system(size: 9, weight: .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundStyle(onDark ? Color.white.opacity(0.9) : color)
        .background((onDark ? Color.white.opacity(0.16) : color.opacity(0.13)), in: Capsule())
    }
}

/// Battery glyph + percent, red when low, green while charging.
struct BatteryLabel: View {
    let level: Int
    let charging: Bool
    var onDark = false

    private var symbol: String {
        if charging { return "battery.100.bolt" }
        switch level {
        case ..<13: return "battery.0"
        case ..<38: return "battery.25"
        case ..<63: return "battery.50"
        case ..<88: return "battery.75"
        default: return "battery.100"
        }
    }

    private var tint: Color {
        if charging { return Theme.green }
        if level <= 15 { return Theme.red }
        return onDark ? .white.opacity(0.85) : .secondary
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 10))
            Text("\(level)%")
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
        }
        .foregroundStyle(tint)
        .help(charging ? "Charging · \(level)%" : "Battery \(level)%")
    }
}

private let relativeFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .abbreviated
    return formatter
}()

/// "now" for anything under a minute old, or slightly in the future (the phone's clock can run
/// a little ahead of the Mac's, which would otherwise read "in 0 sec"); "5 min ago" otherwise.
func timeAgo(_ date: Date, now: Date = Date()) -> String {
    if now.timeIntervalSince(date) < 60 { return "now" }
    return relativeFormatter.localizedString(for: date, relativeTo: now)
}

// MARK: - Menu bar popover

struct PopoverView: View {
    @ObservedObject var model: BounceModel
    var onPair: () -> Void
    var onQuit: () -> Void

    @State private var tab: Tab = .calls
    @State private var expandedNotifications: Set<UUID> = []
    @State private var replyDrafts: [UUID: String] = [:]
    /// nil = all phones.
    @State private var phoneFilter: String?
    @State private var hoveredNotification: UUID?

    private enum Tab: Hashable {
        case calls
        case apps
        case files
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ForEach(model.activeCalls) { call in
                activeCallBanner(call)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
            }
            if model.isConnected {
                connectedBody
            } else {
                // Paired phones stay listed while offline, so one can still be forgotten.
                if !model.phones.isEmpty { deviceRow }
                waitingBody
            }
            Divider()
            footer
        }
        .frame(width: 380, height: 520)
        .background(PopoverGlass())
        .onChange(of: tab) { value in
            if value == .apps { model.markNotificationsRead() }
        }
        .onReceive(model.$notifications) { _ in
            if tab == .apps { model.markNotificationsRead() }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 48, height: 48)
                .padding(-4)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Bounce")
                    .font(.system(size: 15, weight: .semibold))
                Text(model.connectionSummary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Circle()
                .fill(model.isConnected ? Theme.green : Color.secondary.opacity(0.35))
                .frame(width: 8, height: 8)
                .shadow(color: model.isConnected ? Theme.green.opacity(0.7) : .clear, radius: 4)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    // MARK: Live call

    private func activeCallBanner(_ call: CallRecord) -> some View {
        let ringing = call.state == .ringing
        let tint = ringing ? Theme.red : Theme.green
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ContactAvatar(
                    photo: call.photo,
                    tint: tint,
                    symbol: ringing ? "phone.arrow.down.left.fill" : "phone.fill",
                    size: 32
                )
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(ringing ? "Incoming call" : "On call")
                            .font(.system(size: 10, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(tint)
                        if showsPhoneTags, let tag = phoneTag(call.phoneID, fallback: call.device) {
                            tag
                        }
                    }
                    Text(call.name ?? call.displayNumber)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                    if call.name != nil {
                        Text(call.displayNumber)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Button {
                    copy(call.number)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy number")

                Button {
                    model.hangUp(call)
                } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(Theme.red, in: Circle())
                }
                .buttonStyle(.plain)
                .help(ringing ? "Decline call" : "Hang up")

                if ringing {
                    Button {
                        model.answer(call)
                    } label: {
                        Image(systemName: "phone.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Theme.green, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Answer call")
                }
            }
            if let status = model.commandStatus {
                Text(status)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(10)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tint.opacity(0.25))
        )
    }

    // MARK: Connected

    private var connectedBody: some View {
        VStack(spacing: 0) {
            deviceRow
            tabPicker
            switch tab {
            case .calls: callsList
            case .apps: notificationsList
            case .files: filesList
            }
        }
    }

    private var showsPhoneTags: Bool { model.phones.count > 1 }

    private func phoneTag(_ id: String?, fallback: String?) -> PhoneTag? {
        if let phone = model.phone(id) {
            return PhoneTag(name: phone.name, color: PhonePalette.color(phone.colorIndex))
        }
        return fallback.map { PhoneTag(name: $0, color: .secondary) }
    }

    @ViewBuilder
    private var deviceRow: some View {
        if model.phones.count <= 1, let phone = model.phones.first {
            singlePhoneRow(phone)
        } else {
            phoneStrip
        }
    }

    private func singlePhoneRow(_ phone: Phone) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "iphone")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text(phone.name)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Text("Android \(phone.android)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            if let level = phone.battery, phone.isConnected {
                BatteryLabel(level: level, charging: phone.charging)
            }
            transportBadge(phone)
            pairButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.card.opacity(0.5))
        .contextMenu {
            Button("Forget phone…") { confirmForget(phone) }
        }
    }

    private var pairButton: some View {
        Button(action: onPair) {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(0.10), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Pair a phone")
        .accessibilityLabel("Pair a phone")
    }

    /// Unpairs a phone after the user confirms: it must pair again to reconnect.
    private func confirmForget(_ phone: Phone) {
        let alert = NSAlert()
        alert.messageText = "Forget \(phone.name)?"
        alert.informativeText = "This Mac will stop trusting the phone and disconnect it. "
            + "To use it again, pair it with a QR code or a pairing code."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Forget")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if phoneFilter == phone.id { phoneFilter = nil }
        model.forget(phone.id)
    }

    private func transportBadge(_ phone: Phone) -> some View {
        let tint = phone.isConnected ? Theme.green : Color.secondary
        let usb = phone.transport.lowercased() == "usb"
        let symbol = !phone.isConnected ? "wifi.slash" : (usb ? "cable.connector" : "wifi")
        let help = !phone.isConnected ? "Offline" : (usb ? "Connected over USB" : "Connected over Wi-Fi")
        return Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .frame(width: 24, height: 20)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
            .help(help)
            .accessibilityLabel(help)
    }

    /// Several phones: a card per phone that doubles as the list filter.
    private var phoneStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Phones")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("\(model.connectedPhones.count) of \(model.phones.count) online")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
                pairButton
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterChip(title: "All phones", subtitle: "\(model.phones.count) devices",
                               color: .secondary, symbol: "square.stack", selected: phoneFilter == nil) {
                        phoneFilter = nil
                    }
                    ForEach(model.phones) { phone in
                        phoneCard(phone)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.card.opacity(0.5))
    }

    private func phoneCard(_ phone: Phone) -> some View {
        let color = PhonePalette.color(phone.colorIndex)
        let battery = phone.battery.map { " · \($0)%\(phone.charging ? "⚡︎" : "")" } ?? ""
        let subtitle = phone.isConnected
            ? "\(phone.transport.uppercased())\(battery)"
            : "Offline"
        return filterChip(title: phone.name, subtitle: subtitle, color: color, symbol: "iphone",
                          selected: phoneFilter == phone.id, dimmed: !phone.isConnected) {
            phoneFilter = phoneFilter == phone.id ? nil : phone.id
        }
        .contextMenu {
            Button("Show only this phone") { phoneFilter = phone.id }
            Divider()
            Button("Forget phone…") { confirmForget(phone) }
        }
    }

    private func filterChip(
        title: String, subtitle: String, color: Color, symbol: String,
        selected: Bool, dimmed: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(color)
                        .frame(width: 24, height: 24)
                        .background(color.opacity(0.14), in: Circle())
                    if symbol == "iphone" {
                        Circle()
                            .fill(dimmed ? Color.secondary : Theme.green)
                            .frame(width: 7, height: 7)
                            .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.leading, 5)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selected ? color.opacity(0.16) : Color.secondary.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(selected ? color.opacity(0.6) : .clear, lineWidth: 1)
            )
            .opacity(dimmed && !selected ? 0.55 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var filteredHistory: [CallRecord] {
        guard let phoneFilter else { return model.history }
        return model.history.filter { $0.phoneID == phoneFilter }
    }

    private var filteredNotifications: [AppNotification] {
        guard let phoneFilter else { return model.notifications }
        return model.notifications.filter { $0.phoneID == phoneFilter }
    }

    private var tabPicker: some View {
        Picker("", selection: $tab) {
            Text("Calls").tag(Tab.calls)
            Text(appsTabLabel).tag(Tab.apps)
            Text(filesTabLabel).tag(Tab.files)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    private var appsTabLabel: String {
        model.unreadNotifications > 0 ? "Apps · \(model.unreadNotifications)" : "Apps"
    }

    private var filesTabLabel: String {
        let moving = model.transfers.filter { !$0.state.isFinished }.count
        return moving > 0 ? "Files · \(moving)" : "Files"
    }

    private var filesList: some View {
        FilesView(
            transfers: model.transfers,
            phones: model.connectedPhones,
            defaultPhoneID: phoneFilter ?? model.defaultFilePhoneID,
            tag: { id in showsPhoneTags ? phoneTag(id, fallback: nil) : nil },
            status: model.commandStatus,
            onSend: { urls, phoneID in model.sendFiles(urls, to: phoneID) },
            onCancel: { id in model.cancelTransfer(id) },
            onClear: { model.clearFinishedTransfers() }
        )
    }

    private var callsList: some View {
        VStack(spacing: 0) {
            listHeader(title: "Recent calls", count: filteredHistory.count, canClear: !model.history.isEmpty) {
                model.clearHistory()
            }
            if filteredHistory.isEmpty {
                emptyState(
                    symbol: "phone.badge.checkmark",
                    title: "No calls yet",
                    subtitle: "Incoming calls show up here and as an alert."
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredHistory) { record in
                            CallRow(
                                record: record,
                                tag: showsPhoneTags ? phoneTag(record.phoneID, fallback: record.device) : nil,
                                phones: model.connectedPhones,
                                onCallBack: { phoneID in model.callBack(record.number, from: phoneID ?? record.phoneID) },
                                onDelete: { model.removeHistory(record.id) }
                            )
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private var notificationsList: some View {
        VStack(spacing: 0) {
            listHeader(
                title: "App notifications",
                count: filteredNotifications.count,
                canClear: !model.notifications.isEmpty
            ) {
                model.clearNotifications()
            }
            if filteredNotifications.isEmpty {
                emptyState(
                    symbol: "bell.slash",
                    title: "No app notifications",
                    subtitle: "Enable notification access on the phone to mirror WhatsApp, Messenger and others."
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredNotifications) { item in
                            notificationRow(item)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private func listHeader(
        title: String,
        count: Int,
        canClear: Bool,
        clear: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("\(count)")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
            Spacer()
            if canClear {
                Button("Clear", action: clear)
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    private func emptyState(symbol: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 26))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.system(size: 12, weight: .medium))
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 30)
    }

    // MARK: Waiting

    private var waitingBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Waiting for your phone")
                    .font(.system(size: 13, weight: .semibold))
                Text("Start Bounce on Android. It reconnects automatically.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.phones.isEmpty {
                Button(action: onPair) {
                    Label("Pair a phone", systemImage: "qrcode")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }

            step(
                number: 1,
                title: "USB",
                detail: "adb reverse tcp:8765 tcp:8765",
                symbol: "cable.connector"
            )
            step(
                number: 2,
                title: "Wi-Fi",
                detail: "Same network. The phone finds this Mac automatically.",
                symbol: "wifi"
            )
            step(
                number: 3,
                title: "Listening",
                detail: "TCP \(model.port) · discovery UDP 8766",
                symbol: "antenna.radiowaves.left.and.right"
            )

            if let error = model.lastError {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func step(number: Int, title: String, detail: String, symbol: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.secondary.opacity(0.12))
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 26, height: 26)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(number). \(title)")
                    .font(.system(size: 12, weight: .medium))
                Text(detail)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Toggle(isOn: $model.soundEnabled) {
                Label("Sound", systemImage: "speaker.wave.2")
                    .font(.system(size: 11))
            }
            .toggleStyle(.switch)
            .controlSize(.mini)

            Spacer()

            Button("Quit") {
                onQuit()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

// MARK: - Call row

private struct CallRow: View {
    let record: CallRecord
    var tag: PhoneTag?
    var phones: [Phone]
    /// nil = the phone the call came in on.
    var onCallBack: (String?) -> Void
    var onDelete: () -> Void
    @State private var hovered = false

    private var tint: Color {
        switch record.state {
        case .ringing: return Theme.red
        case .answered: return Theme.green
        case .missed: return Theme.amber
        case .ended: return .secondary
        }
    }

    private var symbol: String {
        switch record.state {
        case .ringing: return "phone.arrow.down.left"
        case .answered: return "phone.fill"
        case .missed: return "phone.down.fill"
        case .ended: return "phone.down"
        }
    }

    private var stateText: String {
        switch record.state {
        case .ringing: return "ringing"
        case .answered: return "answered"
        case .missed: return "missed"
        case .ended: return "ended"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            ContactAvatar(photo: record.photo, tint: tint, symbol: symbol, size: 30)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(record.name ?? record.displayNumber)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    if let tag { tag.layoutPriority(-1) }
                }
                if let name = record.name, !name.isEmpty {
                    Text("\(record.displayNumber) · \(stateText) · \(timeAgo(record.startedAt))")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("\(stateText) · \(timeAgo(record.startedAt))")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if record.state == .ringing {
                Text("LIVE")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Theme.red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Theme.red.opacity(0.12), in: Capsule())
            } else if record.state == .missed {
                Button { onCallBack(nil) } label: {
                    Label("Call back", systemImage: "phone.arrow.up.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Theme.amber)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.amber.opacity(0.13), in: Capsule())
                }
                .buttonStyle(.plain)
            } else if let duration = record.duration, duration > 0, !hovered {
                Text(PhoneNumber.durationText(duration))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if hovered, record.state != .ringing {
                RemoveButton(help: "Remove from history", action: onDelete)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(hovered ? 0.08 : 0.001))
        )
        .onHover { hovered = $0 }
        .contextMenu {
            if phones.count > 1 {
                Menu("Call back from") {
                    ForEach(phones) { phone in
                        Button(phone.id == record.phoneID ? "\(phone.name) (received on)" : phone.name) {
                            onCallBack(phone.id)
                        }
                    }
                }
            } else {
                Button("Call back") { onCallBack(nil) }
            }
            Button("Copy number") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(record.number, forType: .string)
            }
            Divider()
            Button("Delete", action: onDelete)
        }
    }
}

// MARK: - Notification row

extension PopoverView {
    private func notificationRow(_ item: AppNotification) -> some View {
        let isExpanded = expandedNotifications.contains(item.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                AppIconBadge(icon: item.iconData, symbol: "bell.fill", tint: Theme.blue, size: 30)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.app.uppercased())
                            .font(.system(size: 9, weight: .bold))
                            .tracking(0.5)
                            .foregroundStyle(Theme.blue)
                            .lineLimit(1)
                        if showsPhoneTags, let tag = phoneTag(item.phoneID, fallback: item.device) {
                            tag.layoutPriority(-1)
                        }
                        Spacer()
                        Text(timeAgo(item.receivedAt))
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                        if hoveredNotification == item.id {
                            RemoveButton(help: "Remove notification") {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    model.removeNotification(item.id)
                                }
                            }
                        } else {
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .frame(width: 18, height: 18)
                        }
                    }
                    if !item.title.isEmpty {
                        Text(item.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    if !isExpanded, !item.body.isEmpty {
                        Text(item.body)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                toggleExpanded(item.id)
            }

            if isExpanded {
                if !item.body.isEmpty {
                    Text(item.body)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.leading, 40)
                }
                if item.canReply {
                    HStack(spacing: 6) {
                        TextField("Reply…", text: replyBinding(item))
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
                            .onSubmit { sendReply(item) }
                        Button("Send") { sendReply(item) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled((replyDrafts[item.id] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .padding(.leading, 40)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(hoveredNotification == item.id ? 0.08 : 0))
        )
        .onHover { inside in
            if inside { hoveredNotification = item.id }
            else if hoveredNotification == item.id { hoveredNotification = nil }
        }
        .contextMenu {
            Button("Copy") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                let text = item.title.isEmpty ? item.body : "\(item.title)\n\(item.body)"
                pasteboard.setString(text, forType: .string)
            }
            Divider()
            Button("Delete") { model.removeNotification(item.id) }
        }
    }

    private func toggleExpanded(_ id: UUID) {
        if expandedNotifications.contains(id) {
            expandedNotifications.remove(id)
        } else {
            expandedNotifications.insert(id)
        }
    }

    private func replyBinding(_ item: AppNotification) -> Binding<String> {
        Binding(
            get: { replyDrafts[item.id] ?? "" },
            set: { replyDrafts[item.id] = $0 }
        )
    }

    private func sendReply(_ item: AppNotification) {
        let text = (replyDrafts[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.reply(to: item, text: text)
        replyDrafts[item.id] = ""
    }
}

// MARK: - Floating call alert

struct IncomingCallView: View {
    let call: CallRecord
    let device: DeviceInfo?
    var phoneCount: Int = 1
    let onDismiss: () -> Void
    let onCopy: () -> Void
    let onAnswer: () -> Void
    let onDecline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "phone.arrow.down.left.circle.fill")
                    .font(.system(size: 20))
                Text("INCOMING CALL")
                    .font(.system(size: 10.5, weight: .bold))
                    .tracking(1.4)
                Spacer()
                if phoneCount > 1, let name = call.device {
                    PhoneTag(name: name, color: .white, onDark: true)
                }
                Text(call.transport.uppercased())
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.8)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.16), in: Capsule())
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 22, height: 22)
                        .background(.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Hide alert")
            }
            .foregroundStyle(.white.opacity(0.92))

            HStack(spacing: 12) {
                ContactAvatar(
                    photo: call.photo,
                    tint: .white,
                    symbol: "phone.fill",
                    size: 46
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(call.name ?? call.displayNumber)
                        .font(.system(size: 27, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if call.name != nil {
                        Text(call.displayNumber)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
            }

            HStack(spacing: 8) {
                if let name = call.device {
                    Text(device?.name == name ? "\(name) · Android \(device?.android ?? "?")" : name)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)
                } else if let device {
                    Text("\(device.name) · Android \(device.android)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)
                }
                Spacer(minLength: 4)
                Button("Copy", action: onCopy)
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.white.opacity(0.14), in: Capsule())
                    .fixedSize()
                Button(action: onDecline) {
                    Label("Decline", systemImage: "phone.down.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                Button(action: onAnswer) {
                    Label("Answer", systemImage: "phone.fill")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(Color(red: 0.05, green: 0.42, blue: 0.22))
                        .lineLimit(1)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 6)
                        .background(.white, in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .padding(18)
        .frame(width: 380, height: 190, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.82, green: 0.16, blue: 0.24),
                            Color(red: 0.48, green: 0.04, blue: 0.12)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.14))
        )
        .padding(12)
    }
}

// MARK: - Floating missed call card

struct MissedCallView: View {
    let call: CallRecord
    let onCallBack: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: 15))
                Text("MISSED CALL")
                    .font(.system(size: 10.5, weight: .bold))
                    .tracking(1.3)
                Spacer()
                if let name = call.device {
                    PhoneTag(name: name, color: .white, onDark: true)
                }
                Text(timeAgo(call.startedAt))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.6))
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 20, height: 20)
                        .background(.white.opacity(0.13), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(.white.opacity(0.92))

            HStack(spacing: 12) {
                ContactAvatar(
                    photo: call.photo,
                    tint: .white,
                    symbol: "phone.down.fill",
                    size: 40
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(call.name ?? call.displayNumber)
                        .font(.system(size: 21, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if call.name != nil {
                        Text(call.displayNumber)
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                    }
                }
            }

            HStack(spacing: 8) {
                Spacer()
                Button(action: onCallBack) {
                    Label("Call back", systemImage: "phone.arrow.up.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(red: 0.23, green: 0.13, blue: 0.02))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.white, in: Capsule())
                }
                .buttonStyle(.plain)
                Button("Dismiss", action: onDismiss)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.white.opacity(0.14), in: Capsule())
            }
        }
        .padding(16)
        .frame(width: 380, height: 176, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.72, green: 0.47, blue: 0.10),
                            Color(red: 0.42, green: 0.25, blue: 0.03)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12))
        )
        .padding(12)
    }
}

// MARK: - Floating notification banner

struct NotificationView: View {
    let item: AppNotification
    let onDismiss: () -> Void
    let onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                AppIconBadge(icon: item.iconData, symbol: "bell.badge.fill", tint: .white, size: 22)
                Text("NOTIFICATION")
                    .font(.system(size: 10.5, weight: .bold))
                    .tracking(1.3)
                Spacer()
                Text(item.app.isEmpty ? "APP" : item.app.uppercased())
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.7)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.14), in: Capsule())
            }
            .foregroundStyle(.white.opacity(0.9))

            Text(item.headline)
                .font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            if !item.body.isEmpty {
                Text(item.body)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Text(timeAgo(item.receivedAt))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                if let name = item.device {
                    PhoneTag(name: name, color: .white, onDark: true)
                }
                Spacer()
                Button("Copy", action: onCopy)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.white.opacity(0.14), in: Capsule())
                Button("Dismiss", action: onDismiss)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(red: 0.08, green: 0.11, blue: 0.17))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.white, in: Capsule())
            }
        }
        .padding(16)
        .frame(width: 380, height: 152, alignment: .topLeading)
        .background(FrostedCard(cornerRadius: 18))
        .padding(12)
    }
}


// MARK: - Frosted glass

/// Live blur of whatever is behind the window. Always `.active`, because a non-activating panel
/// is never the key window and SwiftUI materials would fall back to the flat inactive look.
struct VisualEffectBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        view.maskImage = cornerRadius > 0 ? Self.mask(cornerRadius) : nil
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.maskImage = cornerRadius > 0 ? Self.mask(cornerRadius) : nil
    }

    /// Stretchable rounded-rect mask, so the blur has the card's corners.
    private static func mask(_ radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

/// Frosted backdrop for the menu-bar popover: blurs the desktop behind it, dark or light to
/// match the system appearance.
struct PopoverGlass: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VisualEffectBlur(material: scheme == .dark ? .hudWindow : .popover, cornerRadius: 0)
            .ignoresSafeArea()
    }
}

/// Dark frosted-glass card: soft drop shadow, blurred backdrop, a light dark tint so white text
/// stays readable on any wallpaper, and a hairline edge.
struct FrostedCard: View {
    var cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            // Only the shadow shows: the blur above samples the desktop, not this layer.
            shape.fill(.black.opacity(0.35))
                .shadow(color: .black.opacity(0.35), radius: 20, y: 10)
            VisualEffectBlur(cornerRadius: cornerRadius)
            shape.fill(
                LinearGradient(
                    colors: [
                        Color(red: 0.10, green: 0.14, blue: 0.22).opacity(0.55),
                        Color(red: 0.03, green: 0.05, blue: 0.09).opacity(0.70)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            shape.strokeBorder(.white.opacity(0.16))
        }
    }
}

// MARK: - Remove button

/// Small round ✕ shown on hover to remove one row.
struct RemoveButton: View {
    let help: String
    let action: () -> Void
    @State private var pressedHover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(pressedHover ? Color.white : Color.secondary)
                .frame(width: 18, height: 18)
                .background(
                    Circle().fill(pressedHover ? Color(red: 0.94, green: 0.27, blue: 0.33) : Color.secondary.opacity(0.16))
                )
        }
        .buttonStyle(.plain)
        .onHover { pressedHover = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Avatars

/// Round contact photo, or a tinted symbol when the phone sent none.
struct ContactAvatar: View {
    let photo: Data?
    let tint: Color
    let symbol: String
    var size: CGFloat = 30

    var body: some View {
        Group {
            if let photo, let image = NSImage(data: photo) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: size, height: size)
                    .background(tint.opacity(0.13), in: Circle())
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// Rounded app icon, or a tinted symbol when the app sent none.
struct AppIconBadge: View {
    let icon: Data?
    let symbol: String
    let tint: Color
    var size: CGFloat = 30

    var body: some View {
        Group {
            if let icon, let image = NSImage(data: icon) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.38, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: size, height: size)
                    .background(tint.opacity(0.14))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
    }
}
