import Foundation
import Combine

/// Observable state shared by the menu bar app and (optionally) other UIs.
public final class BridgeModel: ObservableObject {
    @Published public private(set) var isListening = false
    @Published public private(set) var clientCount = 0
    @Published public private(set) var device: DeviceInfo?
    @Published public private(set) var activeCall: CallRecord?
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

    private static let soundKey = "droidbridge.soundEnabled"

    public let port: UInt16
    private let server: BridgeServer
    private let discovery: DiscoveryResponder
    private var devicesByHost: [String: DeviceInfo] = [:]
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
        self.server = BridgeServer(port: port)
        self.discovery = DiscoveryResponder(tcpPort: port)
        wireServer()
    }

    public func start() {
        guard !isListening else { return }
        statusText = "Starting…"
        lastError = nil
        server.start()
        discovery.start()
    }

    public func stop() {
        server.stop()
        discovery.stop()
        isListening = false
        clientCount = 0
        statusText = "Stopped"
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

    // MARK: - Phone commands

    public func answerCall() {
        send(action: "answer", status: "Answering…")
    }

    public func hangUpCall() {
        send(action: "hangup", status: "Hanging up…")
    }

    public func callBack(_ number: String) {
        guard !number.isEmpty else { return }
        showCommandStatus("Calling…")
        server.broadcast(BridgeMessage(type: "command", number: number, action: "dial"))
    }

    public func reply(to item: AppNotification, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !item.notificationKey.isEmpty else {
            showCommandStatus("This notification cannot be replied to")
            return
        }
        showCommandStatus("Sending reply…")
        server.broadcast(BridgeMessage(type: "reply", key: item.notificationKey, text: trimmed))
    }

    private func send(action: String, status: String) {
        guard isConnected else {
            showCommandStatus("Phone is not connected")
            return
        }
        showCommandStatus(status)
        server.broadcast(BridgeMessage(type: "command", action: action))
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
        guard isConnected else { return "Waiting for phone" }
        let transport = device?.transport.uppercased() ?? "—"
        return "Connected · \(transport)"
    }

    // MARK: - Server wiring

    private func wireServer() {
        server.onListening = { [weak self] _ in
            self?.isListening = true
            self?.statusText = "Listening on port \(self?.port ?? 0)"
        }
        server.onClientsChanged = { [weak self] count in
            guard let self else { return }
            self.clientCount = count
            if count == 0 {
                self.statusText = "Waiting for phone"
                self.device = nil
                self.activeCall = nil
            } else {
                self.statusText = "Phone connected"
            }
        }
        server.onError = { [weak self] message in
            self?.lastError = message
            self?.statusText = "Error"
        }
        server.onEvent = { [weak self] message, peer in
            self?.ingest(message, peer: peer)
        }
    }

    // MARK: - Protocol handling

    private func ingest(_ message: BridgeMessage, peer: Peer) {
        switch message.type {
        case "hello":
            let transport = message.transport ?? peer.transport
            let info = DeviceInfo(
                name: message.device ?? "Android device",
                android: message.android ?? "?",
                transport: transport
            )
            devicesByHost[peer.host] = info
            device = info
            statusText = "Phone connected"
        case "call":
            guard let state = message.state else { return }
            applyCall(state: state, message: message, peer: peer)
        case "notification":
            applyNotification(message)
        case "result":
            let action = message.action ?? "command"
            if message.ok == true {
                showCommandStatus(action == "reply" ? "Reply sent" : "Done")
            } else {
                showCommandStatus(message.message ?? "Command failed")
            }
        default:
            break
        }
    }

    private func applyCall(state: CallState, message: BridgeMessage, peer: Peer) {
        let transport = message.transport ?? peer.transport
        let sourceDevice = devicesByHost[peer.host]
        let number = (message.number?.isEmpty == false ? message.number! : "Unknown number")
        let startedAt = message.ts.map { Date(timeIntervalSince1970: $0) } ?? Date()

        switch state {
        case .ringing:
            let key = "\(number)|\(Int(startedAt.timeIntervalSince1970))"
            if key == lastRingKey, Date().timeIntervalSince(lastRingAt) < 5 { return }
            lastRingKey = key
            lastRingAt = Date()

            let contactPhoto = message.photo.flatMap { Data(base64Encoded: $0) }
            let record = CallRecord(
                number: number,
                name: message.name,
                state: .ringing,
                startedAt: startedAt,
                device: sourceDevice?.name ?? device?.name,
                transport: transport,
                photo: contactPhoto
            )
            activeCall = record
            history.insert(record, at: 0)
            trimHistory()
            onRinging?(record)
            onCallChanged?(record)

        case .answered, .ended, .missed:
            guard var record = activeCall else {
                // Bridge started mid-call: synthesise a record.
                let fallback = CallRecord(
                    number: number,
                    name: message.name,
                    state: state,
                    startedAt: startedAt,
                    endedAt: state == .answered ? nil : Date(),
                    duration: message.durationSec,
                    device: sourceDevice?.name ?? device?.name,
                    transport: transport,
                    photo: message.photo.flatMap { Data(base64Encoded: $0) }
                )
                if state == .answered {
                    activeCall = fallback
                    history.insert(fallback, at: 0)
                } else {
                    history.insert(fallback, at: 0)
                }
                trimHistory()
                onCallChanged?(fallback)
                return
            }

            record.state = state
            record.duration = message.durationSec ?? record.duration
            if record.name == nil, let name = message.name, !name.isEmpty {
                record.name = name
            }
            if record.photo == nil, let photo = message.photo.flatMap({ Data(base64Encoded: $0) }) {
                record.photo = photo
            }
            if state == .answered {
                activeCall = record
            } else {
                record.endedAt = Date()
                activeCall = nil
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

    private func applyNotification(_ message: BridgeMessage) {
        let app = message.app?.isEmpty == false ? message.app! : "App"
        let title = message.title ?? ""
        let body = message.body ?? ""
        guard !title.isEmpty || !body.isEmpty else { return }

        let key = "\(message.package ?? app)|\(message.key ?? "" )|\(title)|\(body)"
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
            iconData: message.icon.flatMap { Data(base64Encoded: $0) }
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
