import Foundation
import Combine

/// Observable state shared by the menu bar app and (optionally) other UIs.
public final class BounceModel: ObservableObject {
    @Published public private(set) var isListening = false
    @Published public private(set) var clientCount = 0
    /// Every phone seen since launch; connected ones first, then by first connection.
    @Published public private(set) var phones: [Phone] = []
    /// Live calls, at most one per phone, newest first.
    @Published public private(set) var activeCalls: [CallRecord] = []
    @Published public private(set) var history: [CallRecord] = []
    @Published public private(set) var notifications: [AppNotification] = []
    @Published public private(set) var unreadNotifications = 0
    @Published public private(set) var statusText = "Stopped"
    @Published public private(set) var lastError: String?
    @Published public private(set) var commandStatus: String?
    @Published public var soundEnabled: Bool {
        didSet { UserDefaults.standard.set(soundEnabled, forKey: Self.soundKey) }
    }

    /// Fired exactly once when a call starts ringing.
    public var onRinging: ((CallRecord) -> Void)?
    /// Fired on every call state change, including ringing.
    public var onCallChanged: ((CallRecord) -> Void)?
    /// Fired when a new app notification arrives.
    public var onNotification: ((AppNotification) -> Void)?

    private static let soundKey = "bounce.soundEnabled"

    public let port: UInt16
    /// Nil only if the TLS identity could not be loaded; `start()` then reports the error.
    private let server: BounceServer?
    private let discovery: DiscoveryResponder?
    private let identityError: String?
    /// Connection (`Peer.id`) → phone id, set by `hello`.
    private var phoneByConnection: [UUID: String] = [:]
    /// Phone id → its newest live connection.
    private var connectionByPhone: [String: UUID] = [:]
    private var nextColorIndex = 0
    private var lastRingKey: String?
    private var lastRingAt: Date = .distantPast
    private var lastNotificationKey: String?
    private var lastNotificationAt: Date = .distantPast
    private var statusClearWork: DispatchWorkItem?

    public init(port: UInt16 = 8765) {
        if UserDefaults.standard.object(forKey: Self.soundKey) == nil {
            soundEnabled = true
        } else {
            soundEnabled = UserDefaults.standard.bool(forKey: Self.soundKey)
        }
        self.port = port
        // Shared identity and trust store in ~/Library/Application Support/Bounce/.
        // Pairing is wired up in the model later; until then no new phone can pair.
        do {
            let identity = try DeviceIdentity.loadOrCreate(commonName: Host.current().localizedName ?? "Mac")
            let server = BounceServer(port: port, identity: identity, trust: TrustStore())
            server.pairingOpen = { false }
            self.server = server
            self.discovery = DiscoveryResponder(tcpPort: port,
                                                fingerprintPrefix: Pairing.hexPrefix(identity.fingerprint))
            self.identityError = nil
        } catch {
            self.server = nil
            self.discovery = nil
            self.identityError = "Cannot load TLS identity: \(error)"
        }
        wireServer()
    }

    public func start() {
        guard !isListening else { return }
        statusText = "Starting…"
        lastError = nil
        guard let server, let discovery else {
            lastError = identityError
            statusText = "Error"
            return
        }
        server.start()
        discovery.start()
    }

    public func stop() {
        server?.stop()
        discovery?.stop()
        isListening = false
        clientCount = 0
        phoneByConnection.removeAll()
        connectionByPhone.removeAll()
        activeCalls.removeAll()
        for index in phones.indices { phones[index].isConnected = false }
        statusText = "Stopped"
    }

    /// Forgets phones that are no longer connected.
    public func forgetDisconnectedPhones() {
        phones.removeAll { !$0.isConnected }
    }

    public func clearHistory() {
        history.removeAll()
    }

    public func clearNotifications() {
        notifications.removeAll()
        unreadNotifications = 0
    }

    public func removeNotification(_ id: UUID) {
        notifications.removeAll { $0.id == id }
        unreadNotifications = min(unreadNotifications, notifications.count)
    }

    public func removeHistory(_ id: UUID) {
        history.removeAll { $0.id == id }
    }

    public func markNotificationsRead() {
        if unreadNotifications != 0 { unreadNotifications = 0 }
    }

    // MARK: - Phones

    public var connectedPhones: [Phone] { phones.filter(\.isConnected) }

    public func phone(_ id: String?) -> Phone? {
        guard let id else { return nil }
        return phones.first { $0.id == id }
    }

    /// Most relevant live call: a ringing one wins, then the newest.
    public var activeCall: CallRecord? {
        activeCalls.first { $0.state == .ringing } ?? activeCalls.first
    }

    public var ringingCalls: [CallRecord] { activeCalls.filter { $0.state == .ringing } }

    /// The only connected phone, or the newest one when several are connected.
    public var device: DeviceInfo? {
        connectedPhones.max { $0.connectedAt < $1.connectedAt }?.info
    }

    // MARK: - Phone commands

    public func answer(_ call: CallRecord) {
        send(BounceMessage(type: "command", action: "answer"), to: call.phoneID, status: "Answering…")
    }

    public func hangUp(_ call: CallRecord) {
        send(BounceMessage(type: "command", action: "hangup"), to: call.phoneID, status: "Hanging up…")
    }

    /// Dials `number` from `phoneID`, or from the only/newest connected phone when nil.
    public func callBack(_ number: String, from phoneID: String? = nil) {
        guard !number.isEmpty else { return }
        let target = phoneID ?? defaultPhoneID
        send(BounceMessage(type: "command", number: number, action: "dial"), to: target, status: "Calling…")
    }

    public func reply(to item: AppNotification, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !item.notificationKey.isEmpty else {
            showCommandStatus("This notification cannot be replied to")
            return
        }
        send(BounceMessage(type: "reply", key: item.notificationKey, text: trimmed),
             to: item.phoneID ?? defaultPhoneID, status: "Sending reply…")
    }

    private var defaultPhoneID: String? {
        connectedPhones.max { $0.connectedAt < $1.connectedAt }?.id
    }

    private func send(_ message: BounceMessage, to phoneID: String?, status: String) {
        guard let phoneID, let connection = connectionByPhone[phoneID] else {
            let name = phone(phoneID)?.name
            showCommandStatus(name.map { "\($0) is not connected" } ?? "Phone is not connected")
            return
        }
        showCommandStatus(status)
        server?.send(message, to: connection)
    }

    private func showCommandStatus(_ text: String) {
        statusClearWork?.cancel()
        commandStatus = text
        let work = DispatchWorkItem { [weak self] in
            self?.commandStatus = nil
        }
        statusClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    public var isConnected: Bool { clientCount > 0 }

    public var connectionSummary: String {
        let connected = connectedPhones
        switch connected.count {
        case 0: return isConnected ? "Connecting…" : "Waiting for phone"
        case 1: return "Connected · \(connected[0].transport.uppercased())"
        default: return "\(connected.count) phones connected"
        }
    }

    // MARK: - Server wiring

    private func wireServer() {
        guard let server else { return }
        server.onListening = { [weak self] _ in
            self?.isListening = true
            self?.statusText = "Listening on port \(self?.port ?? 0)"
        }
        server.onClientsChanged = { [weak self] count in
            guard let self else { return }
            self.clientCount = count
            self.statusText = count == 0 ? "Waiting for phone" : "Phone connected"
        }
        server.onDisconnected = { [weak self] connection in
            self?.connectionClosed(connection)
        }
        server.onError = { [weak self] message in
            self?.lastError = message
            self?.statusText = "Error"
        }
        server.onMessage = { [weak self] message, peer in
            self?.ingest(message, peer: peer)
        }
    }

    private func connectionClosed(_ connection: UUID) {
        guard let phoneID = phoneByConnection.removeValue(forKey: connection) else { return }
        // A newer connection from the same phone may already have replaced this one.
        guard connectionByPhone[phoneID] == connection else { return }
        connectionByPhone[phoneID] = nil
        if let index = phones.firstIndex(where: { $0.id == phoneID }) {
            phones[index].isConnected = false
        }
        sortPhones()
        let dropped = activeCalls.filter { $0.phoneID == phoneID }
        activeCalls.removeAll { $0.phoneID == phoneID }
        dropped.forEach { onCallChanged?($0) }
    }

    private func sortPhones() {
        phones.sort {
            if $0.isConnected != $1.isConnected { return $0.isConnected }
            return $0.colorIndex < $1.colorIndex
        }
    }

    // MARK: - Protocol handling

    private func ingest(_ message: BounceMessage, peer: Peer) {
        switch message.type {
        case "hello":
            registerPhone(message, peer: peer)
        case "call":
            guard let state = message.state else { return }
            applyCall(state: state, message: message, peer: peer)
        case "battery":
            updateBattery(message, phoneID: phoneByConnection[peer.id])
        case "notification":
            applyNotification(message, peer: peer)
        case "result":
            let action = message.action ?? "command"
            let prefix = phones.count > 1 ? (phone(phoneByConnection[peer.id])?.name).map { "\($0): " } ?? "" : ""
            if message.ok == true {
                showCommandStatus(prefix + (action == "reply" ? "Reply sent" : "Done"))
            } else {
                showCommandStatus(prefix + (message.message ?? "Command failed"))
            }
        default:
            break
        }
    }

    private func registerPhone(_ message: BounceMessage, peer: Peer) {
        let name = message.device ?? "Android device"
        // Older phone apps send no deviceId: fall back to the model name.
        let phoneID = message.deviceId.flatMap { $0.isEmpty ? nil : $0 } ?? "name:\(name)"
        phoneByConnection[peer.id] = phoneID
        connectionByPhone[phoneID] = peer.id
        let transport = message.transport ?? peer.transport
        if let index = phones.firstIndex(where: { $0.id == phoneID }) {
            phones[index].name = name
            phones[index].android = message.android ?? phones[index].android
            phones[index].transport = transport
            phones[index].isConnected = true
            phones[index].connectedAt = Date()
        } else {
            phones.append(Phone(id: phoneID, name: name, android: message.android ?? "?",
                                transport: transport, colorIndex: nextColorIndex))
            nextColorIndex += 1
        }
        sortPhones()
        updateBattery(message, phoneID: phoneID)
        statusText = "Phone connected"
    }

    private func updateBattery(_ message: BounceMessage, phoneID: String?) {
        guard let level = message.battery,
              let index = phones.firstIndex(where: { $0.id == phoneID }) else { return }
        phones[index].battery = max(0, min(100, level))
        phones[index].charging = message.charging ?? false
    }

    /// The phone behind a connection; events before `hello` get a temporary id.
    private func phoneID(for peer: Peer) -> String {
        phoneByConnection[peer.id] ?? "conn:\(peer.id.uuidString)"
    }

    private func applyCall(state: CallState, message: BounceMessage, peer: Peer) {
        let transport = message.transport ?? peer.transport
        let phoneID = phoneID(for: peer)
        let deviceName = phone(phoneID)?.name
        let number = (message.number?.isEmpty == false ? message.number! : "Unknown number")
        let startedAt = message.ts.map { Date(timeIntervalSince1970: $0) } ?? Date()
        let photo = message.photo.flatMap { Data(base64Encoded: $0) }

        switch state {
        case .ringing:
            let key = "\(phoneID)|\(number)|\(Int(startedAt.timeIntervalSince1970))"
            if key == lastRingKey, Date().timeIntervalSince(lastRingAt) < 5 { return }
            lastRingKey = key
            lastRingAt = Date()

            let record = CallRecord(
                number: number,
                name: message.name,
                state: .ringing,
                startedAt: startedAt,
                device: deviceName,
                phoneID: phoneID,
                transport: transport,
                photo: photo
            )
            activeCalls.removeAll { $0.phoneID == phoneID }
            activeCalls.insert(record, at: 0)
            history.insert(record, at: 0)
            trimHistory()
            onRinging?(record)
            onCallChanged?(record)

        case .answered, .ended, .missed:
            guard var record = activeCalls.first(where: { $0.phoneID == phoneID }) else {
                // Bridge started mid-call: synthesise a record.
                let fallback = CallRecord(
                    number: number,
                    name: message.name,
                    state: state,
                    startedAt: startedAt,
                    endedAt: state == .answered ? nil : Date(),
                    duration: message.durationSec,
                    device: deviceName,
                    phoneID: phoneID,
                    transport: transport,
                    photo: photo
                )
                if state == .answered {
                    activeCalls.insert(fallback, at: 0)
                }
                history.insert(fallback, at: 0)
                trimHistory()
                onCallChanged?(fallback)
                return
            }

            record.state = state
            record.duration = message.durationSec ?? record.duration
            if record.name == nil, let name = message.name, !name.isEmpty {
                record.name = name
            }
            if record.photo == nil, let photo {
                record.photo = photo
            }
            if state == .answered {
                if let index = activeCalls.firstIndex(where: { $0.id == record.id }) {
                    activeCalls[index] = record
                }
            } else {
                record.endedAt = Date()
                activeCalls.removeAll { $0.id == record.id }
            }
            if let index = history.firstIndex(where: { $0.id == record.id }) {
                history[index] = record
            } else {
                history.insert(record, at: 0)
            }
            trimHistory()
            onCallChanged?(record)
        }
    }

    private func applyNotification(_ message: BounceMessage, peer: Peer) {
        let app = message.app?.isEmpty == false ? message.app! : "App"
        let title = message.title ?? ""
        let body = message.body ?? ""
        guard !title.isEmpty || !body.isEmpty else { return }
        let phoneID = phoneID(for: peer)

        let key = "\(phoneID)|\(message.package ?? app)|\(message.key ?? "" )|\(title)|\(body)"
        if key == lastNotificationKey, Date().timeIntervalSince(lastNotificationAt) < 5 { return }
        lastNotificationKey = key
        lastNotificationAt = Date()

        let item = AppNotification(
            app: app,
            packageName: message.package ?? "",
            title: title,
            body: body,
            receivedAt: message.ts.map { Date(timeIntervalSince1970: $0) } ?? Date(),
            notificationKey: message.key ?? "",
            canReply: message.canReply ?? false,
            iconData: message.icon.flatMap { Data(base64Encoded: $0) },
            phoneID: phoneID,
            device: phone(phoneID)?.name
        )
        notifications.insert(item, at: 0)
        if notifications.count > 100 {
            notifications.removeLast(notifications.count - 100)
        }
        unreadNotifications += 1
        onNotification?(item)
    }

    private func trimHistory() {
        if history.count > 100 {
            history.removeLast(history.count - 100)
        }
    }
}
