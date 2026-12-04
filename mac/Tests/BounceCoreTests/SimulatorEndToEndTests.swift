import XCTest
import Foundation
@testable import BounceCore

/// End to end over real sockets: the real `BounceModel` + `BounceServer` (mutual TLS) on a free
/// loopback port, with identity and trust in a temp directory, driven by `scripts/simulate_call.py`
/// and `openssl s_client` as separate processes. Never touches port 8765/8766 or the app's
/// Application Support directory. Every wait polls against a deadline.
final class SimulatorEndToEndTests: XCTestCase {
    var root: URL!
    var model: BounceModel!
    var port: UInt16 = 0
    var python: String!
    var macFingerprint: Data!

    /// Repo root: this file is mac/Tests/BounceCoreTests/SimulatorEndToEndTests.swift.
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static var script: String { repoRoot.appendingPathComponent("scripts/simulate_call.py").path }

    override func setUpWithError() throws {
        guard let python = Self.which("python3") else { throw XCTSkip("python3 is not on PATH") }
        guard Self.which("openssl") != nil else { throw XCTSkip("openssl is not on PATH") }
        self.python = python
        root = try makeTempDir()
        let macDir = root.appendingPathComponent("mac-identity")
        macFingerprint = try DeviceIdentity.loadOrCreate(directory: macDir, commonName: "E2E Mac").fingerprint
        port = try Self.freePort()
        model = BounceModel(port: port, identityDirectory: macDir,
                            trustURL: root.appendingPathComponent("trusted-phones.json"), discovery: false,
                            downloadFolder: root.appendingPathComponent("Downloads/Bounce"))
        model.start()
        try waitUntil(5, "server listening") { self.model.isListening }
    }

    override func tearDownWithError() throws {
        model?.stop()
        model = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Tests

    func testSimulatorSelfTestMatchesSharedVector() throws {
        let run = try launch(python, [Self.script, "--self-test"])
        try waitForExit(run, 10)
        XCTAssertEqual(run.process.terminationStatus, 0, run.output)
        XCTAssertTrue(run.stdout.contains("code=809176"), run.output)
        // Same vector on the Swift side.
        XCTAssertEqual(Pairing.code(macFingerprint: Data(repeating: 1, count: 32), phoneFingerprint: Data(repeating: 2, count: 32),
                                    phoneNonce: Data(repeating: 3, count: 16), macNonce: Data(repeating: 4, count: 16)),
                       "809176")
    }

    /// Pair by code, then a normal run delivers a call over the trusted connection.
    func testPairByCodeThenCall() throws {
        let simDir = root.appendingPathComponent("sim")
        model.openPairing()

        let pairing = try launch(python, [Self.script, "--pair", "--yes", "--port", "\(port)",
                                          "--identity-dir", simDir.path])
        try waitUntil(20, "pending code on the Mac", or: pairing) { self.model.pendingCode != nil }
        let pending = try XCTUnwrap(model.pendingCode)
        model.confirmCode(peerID: pending.peerID, code: pending.code)
        try waitForExit(pairing, 10)
        XCTAssertEqual(pairing.process.terminationStatus, 0, pairing.output)

        let printed = try XCTUnwrap(Self.firstMatch(#"code: (\d{6})"#, in: pairing.stdout), pairing.output)
        XCTAssertEqual(printed, pending.code)
        let phoneFp = try Self.certificateFingerprint(simDir.appendingPathComponent("cert.pem"))
        XCTAssertEqual(pending.phoneFingerprint, phoneFp)
        XCTAssertTrue(model.trust.isTrusted(phoneFp))
        XCTAssertNil(model.pairing, "pairing ends once a phone pairs")
        let pinned = try String(contentsOf: simDir.appendingPathComponent("mac.fp"), encoding: .utf8)
        XCTAssertEqual(pinned.trimmingCharacters(in: .whitespacesAndNewlines), Pairing.hex(macFingerprint))

        // Normal mode on a new connection: hello, then a ringing call that is missed.
        var rang: [CallRecord] = []
        model.onRinging = { rang.append($0) }
        let call = try launch(python, [Self.script, "--no-answer", "--number", "+15550001234",
                                       "--port", "\(port)", "--identity-dir", simDir.path])
        try waitUntil(15, "ringing call", or: call) { !rang.isEmpty }
        XCTAssertEqual(rang.first?.number, "+15550001234")
        XCTAssertEqual(rang.first?.state, .ringing)
        let phoneID = "sim-" + String(Pairing.hex(phoneFp).prefix(16))
        XCTAssertEqual(rang.first?.phoneID, phoneID)
        XCTAssertEqual(model.phone(phoneID)?.isConnected, true)
        try waitForExit(call, 15)
        XCTAssertEqual(call.process.terminationStatus, 0, call.output)
        XCTAssertEqual(model.history.first?.state, .missed)

        // A pinned fingerprint that is not this Mac's: the simulator refuses to talk.
        let wrongPin = root.appendingPathComponent("sim-wrong-pin")
        try FileManager.default.createDirectory(at: wrongPin, withIntermediateDirectories: true)
        for name in ["key.pem", "cert.pem"] {
            try FileManager.default.copyItem(at: simDir.appendingPathComponent(name),
                                             to: wrongPin.appendingPathComponent(name))
        }
        try (String(repeating: "ab", count: 32) + "\n").write(to: wrongPin.appendingPathComponent("mac.fp"),
                                                              atomically: true, encoding: .utf8)
        let historyBefore = model.history.count
        let mismatch = try launch(python, [Self.script, "--port", "\(port)", "--identity-dir", wrongPin.path])
        try waitForExit(mismatch, 10)
        XCTAssertNotEqual(mismatch.process.terminationStatus, 0, mismatch.output)
        XCTAssertTrue(mismatch.stderr.contains("fingerprint mismatch"), mismatch.output)
        XCTAssertEqual(model.history.count, historyBefore)
    }

    /// A fresh simulator identity, with pairing closed, is refused by the Mac's TLS handshake.
    func testUnpairedSimulatorRejected() throws {
        let fresh = root.appendingPathComponent("sim-fresh")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        // Pin the right Mac so the refusal comes from the Mac, not from the simulator.
        try (Pairing.hex(macFingerprint) + "\n").write(to: fresh.appendingPathComponent("mac.fp"),
                                                       atomically: true, encoding: .utf8)
        let run = try launch(python, [Self.script, "--port", "\(port)", "--identity-dir", fresh.path])
        try waitForExit(run, 20)
        XCTAssertNotEqual(run.process.terminationStatus, 0, run.output)
        XCTAssertTrue(run.stderr.contains("refused") || run.stderr.contains("not paired"), run.output)
        XCTAssertFalse(run.stdout.contains("\"type\": \"call\""), run.output)
        XCTAssertTrue(model.phones.isEmpty)
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertTrue(model.trust.phones.isEmpty)

        // Without a pinned Mac it does not connect at all.
        let unpinned = root.appendingPathComponent("sim-unpinned")
        let run2 = try launch(python, [Self.script, "--port", "\(port)", "--identity-dir", unpinned.path])
        try waitForExit(run2, 20)
        XCTAssertNotEqual(run2.process.terminationStatus, 0, run2.output)
        XCTAssertTrue(run2.stderr.contains("no pinned Mac"), run2.output)
        XCTAssertTrue(model.phones.isEmpty)
    }

    /// No client certificate: the server refuses it with an alert, over TLS 1.3 and TLS 1.2, with
    /// pairing closed and with it open. In TLS 1.3 the client finishes its side of the handshake
    /// before the server checks its certificate, so `-ign_eof` keeps s_client reading (stdin is
    /// /dev/null) until the server's alert arrives instead of racing it to quit.
    func testClientWithoutCertificateFailsHandshake() throws {
        let openssl = try XCTUnwrap(Self.which("openssl"))
        for pairingOpen in [false, true] {
            if pairingOpen { model.openPairing() }
            for version in ["-tls1_3", "-tls1_2"] {
                let run = try launch(openssl, ["s_client", "-connect", "127.0.0.1:\(port)", version, "-ign_eof"])
                try waitForExit(run, 15, killAfter: true)
                let label = "pairing \(pairingOpen ? "open" : "closed"), \(version): \(run.output)"
                XCTAssertFalse(run.timedOut, label)
                XCTAssertNotEqual(run.process.terminationStatus, 0, label)
                XCTAssertTrue(run.stderr.contains("alert"), label)
                XCTAssertTrue(model.phones.isEmpty, label)
                XCTAssertNil(model.pendingCode, label)
            }
        }
    }

    // MARK: - Processes

    final class Running {
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()
        var timedOut = false

        func collect() {
            outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in self?.append(h.availableData, err: false) }
            errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in self?.append(h.availableData, err: true) }
        }

        private func append(_ d: Data, err isErr: Bool) {
            lock.lock(); if isErr { err.append(d) } else { out.append(d) }; lock.unlock()
        }

        /// Stops the handlers and drains what is left once the process has exited.
        func finish() {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            append(outPipe.fileHandleForReading.readDataToEndOfFile(), err: false)
            append(errPipe.fileHandleForReading.readDataToEndOfFile(), err: true)
        }

        var stdout: String { lock.lock(); defer { lock.unlock() }; return String(decoding: out, as: UTF8.self) }
        var stderr: String { lock.lock(); defer { lock.unlock() }; return String(decoding: err, as: UTF8.self) }
        var output: String { "stdout:\n\(stdout)\nstderr:\n\(stderr)" }
    }

    func launch(_ executable: String, _ arguments: [String]) throws -> Running {
        let run = Running()
        run.process.executableURL = URL(fileURLWithPath: executable)
        run.process.arguments = arguments
        run.process.currentDirectoryURL = Self.repoRoot
        run.process.standardInput = FileHandle(forReadingAtPath: "/dev/null")
        run.process.standardOutput = run.outPipe
        run.process.standardError = run.errPipe
        run.collect()
        try run.process.run()
        addTeardownBlock { if run.process.isRunning { run.process.terminate() } }
        return run
    }

    /// Waits for the process to exit; on timeout it is killed and the test fails unless
    /// `killAfter` (then `timedOut` records it).
    func waitForExit(_ run: Running, _ timeout: TimeInterval, killAfter: Bool = false) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while run.process.isRunning && Date() < deadline { spin() }
        if run.process.isRunning {
            run.timedOut = true
            run.process.terminate()
            run.process.waitUntilExit()
            run.finish()
            if !killAfter { XCTFail("process did not exit within \(timeout) s\n\(run.output)") }
            return
        }
        run.process.waitUntilExit()
        run.finish()
    }

    /// Polls `condition` on the main run loop (so model callbacks run) until it holds or the
    /// deadline passes. If `process` exits first, fails at once with its output.
    func waitUntil(_ timeout: TimeInterval, _ what: String, or process: Running? = nil,
                   _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if let process, !process.process.isRunning {
                spin()
                if condition() { return }
                process.finish()
                throw TestError("simulator exited (\(process.process.terminationStatus)) before: \(what)\n\(process.output)")
            }
            if Date() >= deadline {
                if let process { process.process.terminate(); process.process.waitUntilExit(); process.finish() }
                throw TestError("timed out after \(timeout) s waiting for: \(what)\n\(process?.output ?? "")")
            }
            spin()
        }
    }

    func spin() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    struct TestError: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    // MARK: - Helpers

    static func which(_ tool: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        let dirs = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        return dirs.map { "\($0)/\(tool)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// A TCP port that was free on 127.0.0.1 a moment ago.
    static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TestError("socket() failed") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        guard bound else { throw TestError("bind() failed") }
        return UInt16(bigEndian: addr.sin_port)
    }

    /// SHA-256 of the DER inside a PEM certificate.
    static func certificateFingerprint(_ url: URL) throws -> Data {
        let pem = try String(contentsOf: url, encoding: .utf8)
        let body = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        let der = try XCTUnwrap(Data(base64Encoded: body))
        return Pairing.fingerprint(certificateDER: der)
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
