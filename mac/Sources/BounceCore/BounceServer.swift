import Foundation
import Network

/// TCP server that accepts newline-delimited JSON from the Bounce Android app.
public final class BounceServer {
    public var onEvent: ((BounceMessage, Peer) -> Void)?
    public var onClientsChanged: ((Int) -> Void)?
    /// Fired on the main queue when a connection closes, with its `Peer.id`.
    public var onDisconnected: ((UUID) -> Void)?
    public var onListening: ((UInt16) -> Void)?
    public var onError: ((String) -> Void)?

    public let port: UInt16
    private let queue = DispatchQueue(label: "com.bounce.server")
    private var listener: NWListener?
    private var clients: [UUID: Client] = [:]

    private final class Client {
        var id: UUID { peer.id }
        let connection: NWConnection
        let peer: Peer
        var framer = LineFramer()

        init(connection: NWConnection, peer: Peer) {
            self.connection = connection
            self.peer = peer
        }
    }

    public init(port: UInt16 = 8765) {
        self.port = port
    }

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            guard let nwPort = NWEndpoint.Port(rawValue: self.port) else {
                self.reportError("Invalid port \(self.port)")
                return
            }
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.acceptLocalOnly = false
            do {
                let listener = try NWListener(using: parameters, on: nwPort)
                self.listener = listener
                listener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection)
                }
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.notifyListening(self.port)
                    case .failed(let error):
                        self.reportError("Listener failed: \(error.localizedDescription)")
                    case .cancelled:
                        break
                    default:
                        break
                    }
                }
                listener.start(queue: self.queue)
            } catch {
                self.reportError("Cannot listen on port \(self.port): \(error.localizedDescription)")
            }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            for client in self.clients.values {
                client.connection.cancel()
            }
            self.clients.removeAll()
            self.notifyClients(0)
        }
    }

    public func broadcast(_ message: BounceMessage) {
        let data = message.encodedLine()
        queue.async { [weak self] in
            guard let self else { return }
            for client in self.clients.values {
                client.connection.send(content: data, completion: .contentProcessed { _ in })
            }
        }
    }

    /// Sends to one connection only, identified by `Peer.id`.
    public func send(_ message: BounceMessage, to peerID: UUID) {
        let data = message.encodedLine()
        queue.async { [weak self] in
            self?.clients[peerID]?.connection.send(content: data, completion: .contentProcessed { _ in })
        }
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        let peer = Peer(host: Self.hostString(from: connection.endpoint))
        let client = Client(connection: connection, peer: peer)
        clients[client.id] = client
        notifyClients(clients.count)
        NSLog("Bounce: client connected from %@ (%d total)", peer.host, clients.count)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                break
            case .failed, .cancelled:
                self?.drop(client)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(on: client)
    }

    private func receive(on client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                for line in client.framer.append(data) {
                    self.handle(line: line, from: client)
                }
            }
            if isComplete || error != nil {
                self.drop(client)
            } else {
                self.receive(on: client)
            }
        }
    }

    private func handle(line: String, from client: Client) {
        guard let data = line.data(using: .utf8) else { return }
        guard let message = try? JSONDecoder().decode(BounceMessage.self, from: data) else {
            return
        }
        if message.type == "ping" {
            let pong = BounceMessage(type: "pong", ts: Date().timeIntervalSince1970)
            client.connection.send(content: pong.encodedLine(), completion: .contentProcessed { _ in })
            return
        }
        let peer = client.peer
        DispatchQueue.main.async { [weak self] in
            self?.onEvent?(message, peer)
        }
    }

    private func drop(_ client: Client) {
        guard clients.removeValue(forKey: client.id) != nil else { return }
        client.connection.cancel()
        NSLog("Bounce: client disconnected (%d left)", clients.count)
        notifyClients(clients.count)
        let id = client.id
        DispatchQueue.main.async { [weak self] in
            self?.onDisconnected?(id)
        }
    }

    // MARK: - Helpers

    private func notifyClients(_ count: Int) {
        DispatchQueue.main.async { [weak self] in
            self?.onClientsChanged?(count)
        }
    }

    private func notifyListening(_ port: UInt16) {
        DispatchQueue.main.async { [weak self] in
            self?.onListening?(port)
        }
    }

    private func reportError(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onError?(text)
        }
    }

    private static func hostString(from endpoint: NWEndpoint) -> String {
        if case let .hostPort(host, _) = endpoint {
            return "\(host)"
        }
        return "unknown"
    }
}
