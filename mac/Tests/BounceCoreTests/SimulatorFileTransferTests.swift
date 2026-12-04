import XCTest
import CryptoKit
import Foundation
@testable import BounceCore

/// File transfers end to end over real mutual-TLS sockets, driven by `simulate_call.py --push /
/// --fetch / --fetch-raw`, with the download folder in the test's temp directory.
extension SimulatorEndToEndTests {
    var downloads: URL { root.appendingPathComponent("Downloads/Bounce") }
    var simDir: URL { root.appendingPathComponent("sim") }

    /// Pairs the simulator identity in `simDir` by code. Returns its phone id.
    @discardableResult
    func pairSimulator() throws -> String {
        model.openPairing()
        let pairing = try launch(python, [Self.script, "--pair", "--yes", "--port", "\(port)",
                                          "--identity-dir", simDir.path])
        try waitUntil(20, "pending code on the Mac", or: pairing) { self.model.pendingCode != nil }
        let pending = try XCTUnwrap(model.pendingCode)
        model.confirmCode(peerID: pending.peerID, code: pending.code)
        try waitForExit(pairing, 10)
        XCTAssertEqual(pairing.process.terminationStatus, 0, pairing.output)
        let fp = try Self.certificateFingerprint(simDir.appendingPathComponent("cert.pem"))
        return "sim-" + String(Pairing.hex(fp).prefix(16))
    }

    func sim(_ extra: [String]) throws -> Running {
        try launch(python, [Self.script, "--port", "\(port)", "--identity-dir", simDir.path] + extra)
    }

    func makeSource(_ name: String, bytes: Int) throws -> URL {
        let dir = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var d = Data(count: bytes)
        if bytes > 0 { d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, bytes) } }
        let url = dir.appendingPathComponent(name)
        try d.write(to: url)
        return url
    }

    static func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Every entry in the download folder, hidden part files included.
    func downloadEntries() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: downloads.path)) ?? []).sorted()
    }

    // MARK: - Tests

    func testPushThreeFilesInParallelThenSameNameAgain() throws {
        try pairSimulator()
        let files = [try makeSource("empty.bin", bytes: 0),
                     try makeSource("one.bin", bytes: 1 << 20),
                     try makeSource("big.bin", bytes: 64 << 20)]
        var received: [FileTransfer] = []
        model.onFileReceived = { received.append($0) }
        let run = try sim(files.flatMap { ["--push", $0.path] })
        try waitForExit(run, 120)
        XCTAssertEqual(run.process.terminationStatus, 0, run.output)
        XCTAssertEqual(run.stdout.components(separatedBy: "file_done ok=True").count - 1, 3, run.output)
        for src in files {
            let saved = downloads.appendingPathComponent(src.lastPathComponent)
            XCTAssertEqual(try Self.sha256(saved), try Self.sha256(src), src.lastPathComponent)
            let q = FileTransferManager.quarantineValue(saved)
            XCTAssertNotNil(q, "quarantine on \(src.lastPathComponent)")
            XCTAssertTrue(q?.hasPrefix("0081;") == true, q ?? "")
        }
        XCTAssertEqual(downloadEntries(), ["big.bin", "empty.bin", "one.bin"])
        try waitUntil(5, "three done rows") {
            self.model.transfers.filter { if case .done = $0.state { return true }; return false }.count == 3
        }
        XCTAssertEqual(received.count, 3)

        // The same name again is numbered, never overwritten.
        let again = try sim(["--push", files[1].path])
        try waitForExit(again, 60)
        XCTAssertEqual(again.process.terminationStatus, 0, again.output)
        let second = downloads.appendingPathComponent("one (1).bin")
        XCTAssertEqual(try Self.sha256(second), try Self.sha256(files[1]))
        XCTAssertNotNil(FileTransferManager.quarantineValue(second))
        XCTAssertEqual(downloadEntries(), ["big.bin", "empty.bin", "one (1).bin", "one.bin"])
    }

    func testKilledMidTransferLeavesNothing() throws {
        try pairSimulator()
        let big = try makeSource("killed.bin", bytes: 8 << 20)
        let run = try sim(["--push", big.path, "--stall-after", "\(1 << 20)"])
        try waitUntil(30, "stalled after 1 MiB", or: run) {
            run.stdout.contains("stalled killed.bin")
                && self.model.transfers.first { $0.name == "killed.bin" }?.transferred ?? 0 > 0
        }
        XCTAssertEqual(model.transfers.first { $0.name == "killed.bin" }?.state, .active)
        XCTAssertFalse(downloadEntries().isEmpty, "placeholder and part file exist while receiving")
        kill(run.process.processIdentifier, SIGKILL)
        try waitUntil(10, "failed row") {
            if case .failed = self.model.transfers.first(where: { $0.name == "killed.bin" })?.state { return true }
            return false
        }
        try waitUntil(5, "nothing left in the download folder") { self.downloadEntries().isEmpty }
    }

    func testMacServesOfferedFileToTheSamePhone() throws {
        let phoneID = try pairSimulator()
        let src = try makeSource("report.pdf", bytes: 3 << 20)
        let out = root.appendingPathComponent("fetched")
        let run = try sim(["--fetch", "--out-dir", out.path])
        try waitUntil(15, "phone connected", or: run) { self.model.phone(phoneID)?.isConnected == true }
        model.sendFiles([src], to: phoneID)
        try waitForExit(run, 60)
        XCTAssertEqual(run.process.terminationStatus, 0, run.output)
        XCTAssertEqual(try Self.sha256(out.appendingPathComponent("report.pdf")), try Self.sha256(src))
        try waitUntil(5, "done row") { self.model.transfers.first?.state == .done(nil) }
        XCTAssertEqual(model.transfers.first?.direction, .toPhone)
        XCTAssertEqual(model.transfers.first?.transferred, 3 << 20)
    }

    func testFetchUnknownFileIsRefused() throws {
        let phoneID = try pairSimulator()
        // A real offer exists, but neither an unknown id nor an unknown index of it is served.
        let control = try sim(["--fetch", "--out-dir", root.appendingPathComponent("unused").path])
        try waitUntil(15, "phone connected", or: control) { self.model.phone(phoneID)?.isConnected == true }
        let src = try makeSource("a.txt", bytes: 10)
        model.sendFiles([src], to: phoneID)
        let offerID = try XCTUnwrap(model.transfers.first?.offerID)
        try waitForExit(control, 30)
        for target in ["no-such-offer:0", "\(offerID):7"] {
            let run = try sim(["--fetch-raw", target])
            try waitForExit(run, 20)
            XCTAssertEqual(run.process.terminationStatus, 0, run.output)
            XCTAssertTrue(run.stdout.contains("\"ok\": false"), run.output)
            XCTAssertTrue(run.stdout.contains("\"message\": \"Unknown file\""), run.output)
        }
    }

    /// One-off throughput check, skipped unless `BOUNCE_E2E_BIG_FILE` names a file to push.
    func testPushBigFileThroughput() throws {
        guard let path = ProcessInfo.processInfo.environment["BOUNCE_E2E_BIG_FILE"] else {
            throw XCTSkip("set BOUNCE_E2E_BIG_FILE to a large file to measure throughput")
        }
        try pairSimulator()
        let run = try sim(["--push", path])
        try waitForExit(run, 600)
        XCTAssertEqual(run.process.terminationStatus, 0, run.output)
        print(run.stdout.split(separator: "\n").filter { $0.contains("MB/s") }.joined(separator: "\n"))
        let saved = downloads.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
        let attrs = try FileManager.default.attributesOfItem(atPath: saved.path)
        let expected = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual(attrs[.size] as? NSNumber, expected[.size] as? NSNumber)
        try? FileManager.default.removeItem(at: saved)
    }
}
