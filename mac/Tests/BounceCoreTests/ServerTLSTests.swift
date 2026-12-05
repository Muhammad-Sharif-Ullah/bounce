import XCTest
import Network
import Security
@testable import BounceCore

/// Drives a real `BounceServer` on 127.0.0.1:18765 with TLS clients built from temp identities.
/// Every wait is bounded (≤ 3 s) and tearDown cancels the server and every client.
final class ServerTLSTests: XCTestCase {
    static let port: UInt16 = 18765

    var root: URL!
    var serverIdentity: DeviceIdentity!
    var clientIdentity: DeviceIdentity!
    var trust: TrustStore!
    var server: BounceServer!
    var clients: [NWConnection] = []
    let clientQueue = DispatchQueue(label: "test.tls.client")

    override func setUpWithError() throws {
        root = try makeTempDir()
        serverIdentity = try DeviceIdentity.loadOrCreate(directory: root.appendingPathComponent("mac"), commonName: "Test Mac")
        clientIdentity = try DeviceIdentity.loadOrCreate(directory: root.appendingPathComponent("phone"), commonName: "Test Phone")
        trust = TrustStore(fileURL: root.appendingPathComponent("trusted-phones.json"))
        server = BounceServer(port: Self.port, identity: serverIdentity, trust: trust)
    }

    override func tearDownWithError() throws {
        for c in clients { c.cancel() }
        clients.removeAll()
        if let server {
            let stopped = expectation(description: "server stopped")
            server.stop { stopped.fulfill() }
            wait(for: [stopped], timeout: 3)
        }
        server = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Helpers

    private func startServer() {
        let listening = expectation(description: "listening")
        server.onListening = { _ in listening.fulfill() }
        server.start()
        wait(for: [listening], timeout: 3)
    }

    private func tlsClient(identity: DeviceIdentity) throws -> NWConnection {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_local_identity(sec, sec_identity_create(try identity.secIdentity())!)
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        // Test client: accept the server's self-signed certificate.
        sec_protocol_options_set_verify_block(sec, { _, _, complete in complete(true) }, clientQueue)
        return connect(NWParameters(tls: tls, tcp: .init()))
    }

    private func connect(_ params: NWParameters) -> NWConnection {
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!, using: params)
        clients.append(c)
        c.start(queue: clientQueue)
        return c
    }

    private func send(_ text: String, on c: NWConnection) {
        c.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
    }

    /// Fulfilled when the connection fails, is cancelled, or its read side ends.
    private func closedExpectation(_ c: NWConnection, _ label: String) -> XCTestExpectation {
        let e = expectation(description: "closed: \(label)")
        let once = Once { e.fulfill() }
        c.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled, .waiting: once.run()
            default: break
            }
        }
        func read() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, done, error in
                if done || error != nil { once.run() } else { read() }
            }
        }
        read()
        return e
    }

    private var clientFingerprint: Data { clientIdentity.fingerprint }

    private func trustClient() {
        trust.add(TrustedPhone(fingerprint: Pairing.hex(clientFingerprint), name: "Phone", deviceId: nil, pairedAt: Date()))
    }

    // MARK: - Tests

    func testUntrustedRejectedOutsidePairing() throws {
        let delivered = expectation(description: "no message")
        delivered.isInverted = true
        server.onMessage = { _, _ in delivered.fulfill() }
        startServer()

        let c = try tlsClient(identity: clientIdentity)
        let closed = closedExpectation(c, "untrusted")
        send("{\"v\":2,\"type\":\"hello\"}\n", on: c)
        wait(for: [closed], timeout: 2)
        wait(for: [delivered], timeout: 0.5)
    }

    func testUntrustedOnlyPairMessagesWhilePairing() throws {
        server.pairingOpen = { true }
        var received: [(BounceMessage, Peer)] = []
        let gotPair = expectation(description: "pair delivered")
        server.onMessage = { m, p in
            received.append((m, p))
            if m.type == "pair" { gotPair.fulfill() }
        }
        startServer()

        let a = try tlsClient(identity: clientIdentity)
        let aClosed = closedExpectation(a, "hello on pairing-only")
        send("{\"v\":2,\"type\":\"hello\"}\n", on: a)
        wait(for: [aClosed], timeout: 2)

        let b = try tlsClient(identity: clientIdentity)
        send("{\"v\":2,\"type\":\"pair\",\"mode\":\"qr\",\"proof\":\"AA\"}\n", on: b)
        wait(for: [gotPair], timeout: 3)

        XCTAssertEqual(received.map(\.0.type), ["pair"])
        XCTAssertEqual(received.first?.1.fingerprint, clientFingerprint)
        XCTAssertEqual(received.first?.0.mode, "qr")

        // Code pairing's nonce reveal is a pairing message too.
        let gotNonce = expectation(description: "pair_nonce delivered")
        server.onMessage = { m, _ in if m.type == "pair_nonce" { gotNonce.fulfill() } }
        let c = try tlsClient(identity: clientIdentity)
        send("{\"v\":2,\"type\":\"pair\",\"mode\":\"code\",\"commit\":\"AA\"}\n{\"v\":2,\"type\":\"pair_nonce\",\"nonce\":\"AA\"}\n", on: c)
        wait(for: [gotNonce], timeout: 3)
    }

    func testTrustedClientDeliversHello() throws {
        trustClient()
        let gotHello = expectation(description: "hello")
        var peer: Peer?
        server.onMessage = { m, p in
            if m.type == "hello" { peer = p; gotHello.fulfill() }
        }
        startServer()

        let c = try tlsClient(identity: clientIdentity)
        send("{\"v\":2,\"type\":\"hello\",\"device\":\"Pixel\"}\n", on: c)
        wait(for: [gotHello], timeout: 3)
        XCTAssertEqual(peer?.fingerprint, clientFingerprint)
        XCTAssertEqual(peer?.transport, "usb")
    }

    func testPlaintextClientRejected() throws {
        trustClient()
        let delivered = expectation(description: "no message")
        delivered.isInverted = true
        server.onMessage = { _, _ in delivered.fulfill() }
        startServer()

        let c = connect(.tcp)
        let closed = closedExpectation(c, "plaintext")
        send("{\"v\":2,\"type\":\"hello\"}\n", on: c)
        wait(for: [closed], timeout: 2)
        wait(for: [delivered], timeout: 0.5)
    }

    func testTrustedVersionOneClosed() throws {
        trustClient()
        let delivered = expectation(description: "no message")
        delivered.isInverted = true
        server.onMessage = { _, _ in delivered.fulfill() }
        startServer()

        let c = try tlsClient(identity: clientIdentity)
        let closed = closedExpectation(c, "v1")
        send("{\"v\":1,\"type\":\"hello\"}\n", on: c)
        wait(for: [closed], timeout: 2)
        wait(for: [delivered], timeout: 0.5)
    }

    func testFileHeaderHandsOverConnection() throws {
        trustClient()
        let handed = expectation(description: "file connection")
        var fileConnection: FileConnection?
        server.onFileConnection = { fc in fileConnection = fc; handed.fulfill() }
        server.onMessage = { m, _ in XCTFail("unexpected \(m.type)") }
        startServer()

        let c = try tlsClient(identity: clientIdentity)
        send("{\"v\":2,\"type\":\"file_push\",\"id\":\"t1\",\"index\":0,\"size\":5}\nAB\nCD", on: c)
        wait(for: [handed], timeout: 3)
        let fc = try XCTUnwrap(fileConnection)
        defer { fc.cancel() }
        XCTAssertEqual(fc.header.type, "file_push")
        XCTAssertEqual(fc.header.id, "t1")
        XCTAssertEqual(fc.header.size, 5)
        XCTAssertEqual(fc.peer.fingerprint, clientFingerprint)

        // The body bytes after the header line must not be lost to line framing.
        var body = fc.initialData
        let full = expectation(description: "body")
        func read() {
            fc.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
                if let data { body.append(data) }
                if body.count >= 5 { full.fulfill() } else if !done && error == nil { read() }
            }
        }
        if body.count >= 5 { full.fulfill() } else { read() }
        wait(for: [full], timeout: 3)
        XCTAssertEqual(body, Data("AB\nCD".utf8))
    }

    func testUntrustedFileHeaderClosed() throws {
        server.pairingOpen = { true }
        let handed = expectation(description: "no file connection")
        handed.isInverted = true
        server.onFileConnection = { _ in handed.fulfill() }
        startServer()

        let c = try tlsClient(identity: clientIdentity)
        let closed = closedExpectation(c, "untrusted file")
        send("{\"v\":2,\"type\":\"file_fetch\",\"id\":\"t1\"}\n", on: c)
        wait(for: [closed], timeout: 2)
        wait(for: [handed], timeout: 0.5)
    }

    func testCloseAllByFingerprint() throws {
        trustClient()
        let gotHello = expectation(description: "hello")
        server.onMessage = { m, _ in if m.type == "hello" { gotHello.fulfill() } }
        startServer()

        let c = try tlsClient(identity: clientIdentity)
        send("{\"v\":2,\"type\":\"hello\"}\n", on: c)
        wait(for: [gotHello], timeout: 3)
        let closed = closedExpectation(c, "forget")
        server.closeAll(fingerprint: clientFingerprint)
        wait(for: [closed], timeout: 2)
    }

    func testOversizedUnterminatedLineClosesTrustedClient() throws {
        trustClient()
        let gotHello = expectation(description: "hello")
        server.onMessage = { m, _ in if m.type == "hello" { gotHello.fulfill() } }
        startServer()

        let c = try tlsClient(identity: clientIdentity)
        send("{\"v\":2,\"type\":\"hello\"}\n", on: c)
        wait(for: [gotHello], timeout: 3)
        let closed = closedExpectation(c, "oversized line")
        c.send(content: Data(repeating: 0x41, count: 300 * 1024), completion: .contentProcessed { _ in })
        wait(for: [closed], timeout: 3)
    }

    func testLineFramerSignalsOverflow() {
        var f = LineFramer(maxLineLength: 8)
        XCTAssertEqual(f.append(Data("abc\n".utf8)), ["abc"])
        XCTAssertFalse(f.overflowed)
        XCTAssertEqual(f.append(Data("0123456789".utf8)), [])
        XCTAssertTrue(f.overflowed)
        // Once overflowed, the tail of the broken line never comes through as a line.
        XCTAssertEqual(f.append(Data("tail\nnext\n".utf8)), [])

        var g = LineFramer(maxLineLength: 8)
        XCTAssertEqual(g.append(Data("0123456789\nok\n".utf8)), [])
        XCTAssertTrue(g.overflowed)
    }

    func testPairingOnlyConnectionHasLifetimeCap() throws {
        server.pairingOpen = { true }
        server.pairingOnlyLifetime = 0.5
        let gotPair = expectation(description: "pair")
        server.onMessage = { m, _ in if m.type == "pair" { gotPair.fulfill() } }
        startServer()

        let c = try tlsClient(identity: clientIdentity)
        send("{\"v\":2,\"type\":\"pair\",\"mode\":\"code\"}\n", on: c)
        wait(for: [gotPair], timeout: 3)
        let closed = closedExpectation(c, "pairing-only lifetime")
        wait(for: [closed], timeout: 3)
    }

    func testClosePairingOnlyKeepsTrusted() throws {
        trustClient()
        let stranger = try DeviceIdentity.loadOrCreate(directory: root.appendingPathComponent("stranger"),
                                                       commonName: "Stranger")
        server.pairingOpen = { true }
        let gotHello = expectation(description: "hello")
        let gotPair = expectation(description: "pair")
        server.onMessage = { m, _ in
            if m.type == "hello" { gotHello.fulfill() }
            if m.type == "pair" { gotPair.fulfill() }
        }
        startServer()

        let trusted = try tlsClient(identity: clientIdentity)
        send("{\"v\":2,\"type\":\"hello\"}\n", on: trusted)
        let pairing = try tlsClient(identity: stranger)
        send("{\"v\":2,\"type\":\"pair\",\"mode\":\"code\"}\n", on: pairing)
        wait(for: [gotHello, gotPair], timeout: 3)

        let pairingClosed = closedExpectation(pairing, "closePairingOnly")
        let trustedClosed = closedExpectation(trusted, "trusted stays open")
        trustedClosed.isInverted = true
        server.closePairingOnly()
        wait(for: [pairingClosed], timeout: 3)
        wait(for: [trustedClosed], timeout: 0.5)

        // The trusted connection still delivers messages.
        let gotBattery = expectation(description: "battery")
        server.onMessage = { m, _ in if m.type == "battery" { gotBattery.fulfill() } }
        send("{\"v\":2,\"type\":\"battery\",\"battery\":50}\n", on: trusted)
        wait(for: [gotBattery], timeout: 3)
    }

    /// The final `paired` reply reaches the phone before the server closes the connection.
    func testSendAndCloseDeliversFinalLine() throws {
        server.pairingOpen = { true }
        server.onMessage = { [weak server] m, peer in
            if m.type == "pair" {
                server?.send(BounceMessage(type: "paired", ok: false, message: "nope"), toAndClose: peer.id)
            }
        }
        startServer()
        let c = try tlsClient(identity: clientIdentity)
        let gotReply = expectation(description: "paired line")
        let closed = expectation(description: "closed after reply")
        let buffer = Buffer()
        func read() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
                if let data { buffer.append(data) }
                if buffer.text.contains("\"type\":\"paired\"") { gotReply.fulfill(); buffer.clear() }
                if done || error != nil { closed.fulfill() } else { read() }
            }
        }
        read()
        send("{\"v\":2,\"type\":\"pair\",\"mode\":\"qr\",\"proof\":\"AA\"}\n", on: c)
        wait(for: [gotReply, closed], timeout: 3, enforceOrder: true)
    }

    func testDiscoveryReplyCarriesFingerprintPrefix() {
        let fp = Data((0..<32).map { UInt8($0) })
        XCTAssertEqual(DiscoveryResponder.reply(tcpPort: 8765, fingerprintPrefix: Pairing.hexPrefix(fp)),
                       "BOUNCE:8765:0001020304050607")
    }
}

/// Bytes received by a test client, readable from any thread.
private final class Buffer {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    func clear() { lock.lock(); data = Data(); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

/// Runs its closure at most once, from any thread.
private final class Once {
    private let lock = NSLock()
    private var done = false
    private let body: () -> Void
    init(_ body: @escaping () -> Void) { self.body = body }
    func run() {
        lock.lock(); let first = !done; done = true; lock.unlock()
        if first { body() }
    }
}
