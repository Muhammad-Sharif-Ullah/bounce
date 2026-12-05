import Foundation
import Network
import Security

/// Mutual-TLS server for newline-delimited JSON from the Bounce Android app (protocol v2).
///
/// Every client must present a certificate. The verify block accepts a certificate whose SHA-256
/// fingerprint is in the `TrustStore`, or any certificate while `pairingOpen()` is true. A connection
/// from an untrusted fingerprint is *pairing-only*: it may send `pair` and `pair_confirm`, and any
/// other message closes it.
public final class BounceServer {
    public var onMessage: ((BounceMessage, Peer) -> Void)?
    /// Called (on the main queue) with a trusted connection whose first line is a `file_push` or
    /// `file_fetch` header. The receiver owns the connection from then on. If nil, it is closed.
    public var onFileConnection: ((FileConnection) -> Void)?
    /// Fired with the number of trusted (not pairing-only) connections.
    public var onClientsChanged: ((Int) -> Void)?
    /// Fired on the main queue when a connection closes, with its `Peer.id`.
    public var onDisconnected: ((UUID) -> Void)?
    public var onListening: ((UInt16) -> Void)?
    public var onError: ((String) -> Void)?
    /// Asked on the server queue during each TLS handshake. Set it before `start()`.
    public var pairingOpen: () -> Bool = { false }
    /// A pairing-only connection is closed this long after its handshake, whatever it does.
    /// Matches the 120 s pairing window; tests shorten it. Set it before `start()`.
    var pairingOnlyLifetime: TimeInterval = 120

    public let port: UInt16
    private let identity: DeviceIdentity
    private let trust: TrustStore
    private let queue = DispatchQueue(label: "com.bounce.server")
    private var listener: NWListener?
    /// Connections still in the TLS handshake.
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var clients: [UUID: Client] = [:]

    static let receiveSize = 256 * 1024
    static let handshakeTimeout: TimeInterval = 15
    private static let pairingTypes: Set<String> = ["pair", "pair_nonce", "pair_confirm"]
    private static let fileTypes: Set<String> = ["file_push", "file_fetch"]

    private final class Client {
        var id: UUID { peer.id }
        let connection: NWConnection
        let peer: Peer
        let pairingOnly: Bool
        var framer = LineFramer(maxLineLength: BounceServer.receiveSize)
        /// Bytes before the first newline; the first line decides between JSON lines and a file.
        var head = Data()
        var sawFirstLine = false

        init(connection: NWConnection, peer: Peer, pairingOnly: Bool) {
            self.connection = connection
            self.peer = peer
            self.pairingOnly = pairingOnly
        }
    }

    public init(port: UInt16 = 8765, identity: DeviceIdentity, trust: TrustStore) {
        self.port = port
        self.identity = identity
        self.trust = trust
    }

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            guard let nwPort = NWEndpoint.Port(rawValue: self.port) else {
                self.reportError("Invalid port \(self.port)")
                return
            }
            do {
                let parameters = NWParameters(tls: try self.tlsOptions(), tcp: .init())
                parameters.allowLocalEndpointReuse = true
                parameters.acceptLocalOnly = false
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
                    default:
                        break
                    }
                }
                listener.start(queue: self.queue)
            } catch {
                self.reportError("Cannot listen on port \(self.port): \(error)")
            }
        }
    }

    /// Stops listening and closes every connection. `completion` runs on the main queue.
    public func stop(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            if let self {
                self.listener?.cancel()
                self.listener = nil
                for connection in self.pending.values { Self.discard(connection) }
                self.pending.removeAll()
                for client in self.clients.values { Self.discard(client.connection) }
                self.clients.removeAll()
                self.notifyClients(0)
            }
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
    }

    /// Sends to every trusted connection (never to pairing-only ones).
    public func broadcast(_ message: BounceMessage) {
        let data = message.encodedLine()
        queue.async { [weak self] in
            guard let self else { return }
            for client in self.clients.values where !client.pairingOnly {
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

    /// Sends to one connection, then runs `completion` on the main queue once the stack has taken
    /// the bytes (or at once if the connection is gone). Used to close only after a final reply.
    public func send(_ message: BounceMessage, to peerID: UUID, then completion: @escaping () -> Void) {
        let data = message.encodedLine()
        queue.async { [weak self] in
            guard let connection = self?.clients[peerID]?.connection else {
                DispatchQueue.main.async(execute: completion)
                return
            }
            connection.send(content: data, completion: .contentProcessed { _ in
                DispatchQueue.main.async(execute: completion)
            })
        }
    }

    /// Sends a final message, then closes that connection.
    public func send(_ message: BounceMessage, toAndClose peerID: UUID) {
        send(message, to: peerID) { [weak self] in self?.close(peerID: peerID) }
    }

    public func close(peerID: UUID) {
        queue.async { [weak self] in
            guard let self, let client = self.clients[peerID] else { return }
            self.drop(client)
        }
    }

    /// Closes every connection from `fingerprint` (used by Forget).
    public func closeAll(fingerprint: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            for client in self.clients.values where client.peer.fingerprint == fingerprint {
                self.drop(client)
            }
        }
    }

    /// Closes every pairing-only connection (called when the pairing window closes).
    public func closePairingOnly() {
        queue.async { [weak self] in
            guard let self else { return }
            for client in self.clients.values where client.pairingOnly {
                self.drop(client)
            }
        }
    }

    // MARK: - TLS

    private func tlsOptions() throws -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        guard let local = sec_identity_create(try identity.secIdentity()) else {
            throw DeviceIdentity.IdentityError.badCertificate
        }
        sec_protocol_options_set_local_identity(sec, local)
        sec_protocol_options_set_peer_authentication_required(sec, true)
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        // Appending suites restricts TLS 1.2 to exactly these; TLS 1.3 suites are unaffected.
        for suite: tls_ciphersuite_t in [.ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,
                                         .ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,
                                         .ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256] {
            sec_protocol_options_append_tls_ciphersuite(sec, suite)
        }
        let trust = self.trust
        sec_protocol_options_set_verify_block(sec, { [weak self] _, secTrust, complete in
            // Self-signed certificates are pinned by fingerprint; no chain evaluation.
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(secTrust).takeRetainedValue())
                as? [SecCertificate]
            guard let leaf = chain?.first else { complete(false); return }
            let fp = Pairing.fingerprint(certificateDER: SecCertificateCopyData(leaf) as Data)
            complete(trust.isTrusted(fp) || (self?.pairingOpen() ?? false))
        }, queue)
        return tls
    }

    private static func peerFingerprint(_ connection: NWConnection) -> Data? {
        guard let meta = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        else { return nil }
        var leaf: SecCertificate?
        sec_protocol_metadata_access_peer_certificate_chain(meta.securityProtocolMetadata) { cert in
            if leaf == nil { leaf = sec_certificate_copy_ref(cert).takeRetainedValue() }
        }
        guard let leaf else { return nil }
        return Pairing.fingerprint(certificateDER: SecCertificateCopyData(leaf) as Data)
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        pending[key] = connection
        // Handlers capture the connection weakly: Network.framework only closes the socket when the
        // NWConnection is deallocated, so a strong capture would hold a failed connection open.
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                guard self.pending.removeValue(forKey: key) != nil else { return }
                self.handshakeCompleted(connection)
            case .failed, .cancelled:
                if self.pending.removeValue(forKey: key) != nil { Self.discard(connection) }
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.handshakeTimeout) { [weak self] in
            if let connection = self?.pending.removeValue(forKey: key) { Self.discard(connection) }
        }
    }

    private func handshakeCompleted(_ connection: NWConnection) {
        guard let fingerprint = Self.peerFingerprint(connection) else {
            Self.discard(connection)
            return
        }
        // Trust is decided once, here. A connection accepted only because pairing was open stays
        // pairing-only for its whole life, even if the phone becomes trusted while it is open:
        // after pairing the phone reconnects and the new connection is trusted.
        let pairingOnly = !trust.isTrusted(fingerprint)
        let peer = Peer(host: Self.hostString(from: connection.endpoint), fingerprint: fingerprint)
        let client = Client(connection: connection, peer: peer, pairingOnly: pairingOnly)
        clients[client.id] = client
        let id = client.id
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                guard let self, let client = self.clients[id] else { return }
                self.drop(client)
            default:
                break
            }
        }
        if pairingOnly {
            // Strangers admitted during the pairing window must not linger: the model never
            // learns their peer.id unless they send `pair`, so the server enforces the cap.
            queue.asyncAfter(deadline: .now() + pairingOnlyLifetime) { [weak self] in
                guard let self, let client = self.clients[id] else { return }
                self.drop(client)
            }
        } else {
            notifyClients(trustedCount)
        }
        NSLog("Bounce: %@ client %@ connected from %@",
              pairingOnly ? "pairing-only" : "trusted", Pairing.hexPrefix(fingerprint), peer.host)
        receive(on: client)
    }

    private func receive(on client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveSize) { [weak self] data, _, isComplete, error in
            guard let self, self.clients[client.id] != nil else { return }
            if let data, !data.isEmpty, !self.process(data, from: client) {
                return  // closed or handed over
            }
            if isComplete || error != nil {
                self.drop(client)
            } else {
                self.receive(on: client)
            }
        }
    }

    /// Returns false once the connection is closed or handed over, so the caller stops reading.
    private func process(_ data: Data, from client: Client) -> Bool {
        var rest = data
        while !client.sawFirstLine {
            client.head.append(rest)
            rest = Data()
            guard let newline = client.head.firstIndex(of: 0x0A) else {
                if client.head.count > Self.receiveSize { drop(client); return false }
                return true
            }
            let line = Self.lineString(client.head[client.head.startIndex..<newline])
            rest = Data(client.head[client.head.index(after: newline)...])
            client.head = Data()
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            client.sawFirstLine = true
            if let message = Self.decode(line), Self.fileTypes.contains(message.type),
               message.v == BounceMessage.protocolVersion {
                handOver(client, header: message, initialData: rest)
                return false
            }
            if !handle(line: line, from: client) { return false }
        }
        if rest.isEmpty { return true }
        for line in client.framer.append(rest) {
            if !handle(line: line, from: client) { return false }
        }
        if client.framer.overflowed {
            NSLog("Bounce: closing %@ after a line over %d bytes",
                  Pairing.hexPrefix(client.peer.fingerprint), Self.receiveSize)
            drop(client)
            return false
        }
        return true
    }

    /// Returns false if the line closed the connection.
    private func handle(line: String, from client: Client) -> Bool {
        guard let message = Self.decode(line) else {
            if client.pairingOnly { drop(client); return false }
            return true  // trusted phones: ignore a malformed line, as before
        }
        guard message.v == BounceMessage.protocolVersion,
              !Self.fileTypes.contains(message.type),  // only valid as the first line
              !client.pairingOnly || Self.pairingTypes.contains(message.type)
        else {
            NSLog("Bounce: closing %@ after %@ (v%d)", Pairing.hexPrefix(client.peer.fingerprint),
                  message.type, message.v ?? 0)
            drop(client)
            return false
        }
        if message.type == "ping" {
            let pong = BounceMessage(type: "pong", ts: Date().timeIntervalSince1970)
            client.connection.send(content: pong.encodedLine(), completion: .contentProcessed { _ in })
            return true
        }
        let peer = client.peer
        DispatchQueue.main.async { [weak self] in
            self?.onMessage?(message, peer)
        }
        return true
    }

    private func handOver(_ client: Client, header: BounceMessage, initialData: Data) {
        guard !client.pairingOnly else { drop(client); return }
        clients.removeValue(forKey: client.id)
        notifyClients(trustedCount)
        notifyDisconnected(client.id)
        client.connection.stateUpdateHandler = nil
        let file = FileConnection(peer: client.peer, header: header,
                                  connection: client.connection, initialData: initialData)
        DispatchQueue.main.async { [weak self] in
            if let handler = self?.onFileConnection {
                handler(file)
            } else {
                file.cancel()
            }
        }
    }

    private func drop(_ client: Client) {
        guard clients.removeValue(forKey: client.id) != nil else { return }
        Self.discard(client.connection)
        if !client.pairingOnly {
            NSLog("Bounce: client disconnected (%d left)", trustedCount)
            notifyClients(trustedCount)
        }
        notifyDisconnected(client.id)
    }

    // MARK: - Helpers

    private static func discard(_ connection: NWConnection) {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private var trustedCount: Int { clients.values.filter { !$0.pairingOnly }.count }

    private static func decode(_ line: String) -> BounceMessage? {
        try? JSONDecoder().decode(BounceMessage.self, from: Data(line.utf8))
    }

    private static func lineString(_ bytes: Data) -> String {
        var line = String(decoding: bytes, as: UTF8.self)
        if line.hasSuffix("\r") { line.removeLast() }
        return line
    }

    private func notifyDisconnected(_ id: UUID) {
        DispatchQueue.main.async { [weak self] in
            self?.onDisconnected?(id)
        }
    }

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
