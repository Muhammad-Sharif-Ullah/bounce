import XCTest
import Foundation
@testable import BounceCore

/// In-memory `FileChannel`: the test feeds the phone's bytes and reads what the Mac sent.
final class FakeChannel: FileChannel {
    let peer: Peer
    let header: BounceMessage
    private let lock = NSLock()
    private var inbound: [Data] = []
    private var eof = false
    private var waiting: ((Data?, Bool, Error?) -> Void)?
    private var _sent = Data()
    private var _cancelled = false
    private var _receives = 0
    private let initial: Data

    init(peer: Peer, header: BounceMessage, initialData: Data = Data()) {
        self.peer = peer
        self.header = header
        self.initial = initialData
        if !initialData.isEmpty { inbound.append(Data(initialData)) }
    }

    var sent: Data { lock.lock(); defer { lock.unlock() }; return _sent }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
    var receives: Int { lock.lock(); defer { lock.unlock() }; return _receives }

    /// The JSON lines the Mac sent before any raw bytes (just the first for `file_data`).
    var sentLines: [BounceMessage] {
        sent.split(separator: 0x0A).compactMap { try? JSONDecoder().decode(BounceMessage.self, from: Data($0)) }
    }

    /// Bytes the Mac sent after its first line.
    var sentBody: Data {
        let s = sent
        guard let nl = s.firstIndex(of: 0x0A) else { return Data() }
        return Data(s[s.index(after: nl)...])
    }

    func feed(_ d: Data) { lock.lock(); inbound.append(Data(d)); lock.unlock(); pump() }
    func closeFromPhone() { lock.lock(); eof = true; lock.unlock(); pump() }

    private func pump() {
        lock.lock()
        guard let cb = waiting else { lock.unlock(); return }
        if !inbound.isEmpty {
            let d = inbound.removeFirst()
            waiting = nil
            lock.unlock()
            DispatchQueue.global().async { cb(d, false, nil) }
        } else if eof {
            waiting = nil
            lock.unlock()
            DispatchQueue.global().async { cb(nil, true, nil) }
        } else {
            lock.unlock()
        }
    }

    func receive(max: Int, _ cb: @escaping (Data?, Bool, Error?) -> Void) {
        lock.lock()
        _receives += 1
        precondition(waiting == nil, "two receives outstanding")
        if var first = inbound.first, first.count > max {
            inbound[0] = first.subdata(in: max..<first.count)
            first = first.subdata(in: 0..<max)
            lock.unlock()
            DispatchQueue.global().async { cb(first, false, nil) }
            return
        }
        waiting = cb
        lock.unlock()
        pump()
    }

    func send(_ d: Data, done: @escaping (Error?) -> Void) {
        lock.lock(); _sent.append(d); lock.unlock()
        DispatchQueue.global().async { done(nil) }
    }

    func cancel() {
        lock.lock()
        _cancelled = true
        let cb = waiting
        waiting = nil
        lock.unlock()
        if let cb { DispatchQueue.global().async { cb(nil, true, NSError(domain: NSPOSIXErrorDomain, code: Int(ECANCELED))) } }
    }
}

final class FileTransferTests: XCTestCase {
    var root: URL!
    var downloads: URL!
    var model: BounceModel!
    let phoneFp = Data(repeating: 0x42, count: 32)
    let otherFp = Data(repeating: 0x43, count: 32)

    override func setUpWithError() throws {
        root = try makeTempDir()
        downloads = root.appendingPathComponent("Downloads/Bounce")
        model = BounceModel(port: 18798, identityDirectory: root.appendingPathComponent("identity"),
                            trustURL: root.appendingPathComponent("trusted-phones.json"),
                            discovery: false, downloadFolder: downloads)
        model.trust.add(TrustedPhone(fingerprint: Pairing.hex(phoneFp), name: "Pixel", deviceId: "p1", pairedAt: Date()))
        model.trust.add(TrustedPhone(fingerprint: Pairing.hex(otherFp), name: "Other", deviceId: "p2", pairedAt: Date()))
    }

    override func tearDownWithError() throws {
        model = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: Helpers

    private func peer(_ fp: Data? = nil) -> Peer { Peer(host: "10.0.0.9", fingerprint: fp ?? phoneFp) }

    private func push(name: String, size: Int64?, id: String = UUID().uuidString, index: Int = 0,
                      fp: Data? = nil, initial: Data = Data()) -> FakeChannel {
        let header = BounceMessage(type: "file_push", name: name, id: id, index: index, size: size)
        let ch = FakeChannel(peer: peer(fp), header: header, initialData: initial)
        model.acceptFileConnection(ch)
        return ch
    }

    private func fetch(id: String, index: Int, fp: Data? = nil) -> FakeChannel {
        let ch = FakeChannel(peer: peer(fp), header: BounceMessage(type: "file_fetch", id: id, index: index))
        model.acceptFileConnection(ch)
        return ch
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(cond(), "timed out waiting for \(what)")
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: downloads.path)) ?? []).sorted()
    }

    private func transfer(_ id: String) -> FileTransfer? { model.transfers.first { $0.id == id } }

    private func done(_ ch: FakeChannel) -> BounceMessage? { ch.sentLines.last { $0.type == "file_done" } }

    private func random(_ n: Int) -> Data {
        var d = Data(count: n)
        d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, n) }
        return d
    }

    /// Connects a phone on the control channel so it can receive offers.
    private func connectPhone(fp: Data? = nil, deviceId: String = "p1") -> Peer {
        let p = peer(fp)
        model.ingest(BounceMessage(type: "hello", device: "Pixel", android: "15", deviceId: deviceId), peer: p)
        return p
    }

    private func tempFile(_ name: String, _ data: Data) throws -> URL {
        let dir = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent(name)
        try data.write(to: u)
        return u
    }

    // MARK: Receive (phone → Mac)

    func testPushSavesFileWithQuarantineAndRepliesOK() throws {
        let body = random(600_000)
        var received: [FileTransfer] = []
        model.onFileReceived = { received.append($0) }
        let ch = push(name: "photo.jpg", size: Int64(body.count), id: "o1", initial: body.prefix(1000))
        ch.feed(body.dropFirst(1000))
        waitUntil("file_done") { done(ch) != nil && ch.cancelled }
        XCTAssertEqual(done(ch)?.ok, true)
        let url = downloads.appendingPathComponent("photo.jpg")
        XCTAssertEqual(try Data(contentsOf: url), body)
        XCTAssertEqual(names(), ["photo.jpg"])
        let q = try XCTUnwrap(FileTransferManager.quarantineValue(url))
        XCTAssertTrue(q.hasPrefix("0081;"), q)
        XCTAssertTrue(q.contains(";Bounce;"), q)
        waitUntil("done state") { transfer("o1/0")?.state == .done(url) }
        XCTAssertEqual(transfer("o1/0")?.direction, .toMac)
        XCTAssertEqual(transfer("o1/0")?.phoneID, "p1")
        XCTAssertEqual(transfer("o1/0")?.transferred, Int64(body.count))
        waitUntil("onFileReceived") { received.count == 1 }
        XCTAssertEqual(received.first?.id, "o1/0")
    }

    func testReceiveReadsInChunksOfAtMost256KiB() throws {
        let body = random(1_000_000)
        let ch = push(name: "a.bin", size: Int64(body.count))
        ch.feed(body)
        waitUntil("file_done") { done(ch) != nil }
        XCTAssertEqual(done(ch)?.ok, true)
        XCTAssertGreaterThanOrEqual(ch.receives, 4, "1 MB needs at least 4 reads of 256 KiB")
    }

    func testZeroBytePushNeedsNoData() throws {
        let ch = push(name: "empty.txt", size: 0, id: "z")
        waitUntil("file_done") { done(ch) != nil }
        XCTAssertEqual(done(ch)?.ok, true)
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("empty.txt")), Data())
    }

    func testSameNameTwiceIsNumbered() throws {
        for _ in 0..<2 {
            let ch = push(name: "doc.pdf", size: 3)
            ch.feed(Data([1, 2, 3]))
            waitUntil("file_done") { done(ch) != nil }
        }
        XCTAssertEqual(names(), ["doc (1).pdf", "doc.pdf"])
        waitUntil("rows show saved names") { Set(self.model.transfers.map(\.name)) == ["doc.pdf", "doc (1).pdf"] }
    }

    func testUnsafeNameIsSanitised() throws {
        let ch = push(name: "../../.ssh/authorized_keys", size: 1)
        ch.feed(Data([7]))
        waitUntil("file_done") { done(ch) != nil }
        XCTAssertEqual(names(), ["authorized_keys"])
    }

    func testMissingOrNegativeSizeIsRefused() throws {
        for size in [nil, Int64(-1)] {
            let ch = push(name: "x.bin", size: size)
            waitUntil("refusal") { done(ch) != nil && ch.cancelled }
            XCTAssertEqual(done(ch)?.ok, false)
        }
        XCTAssertEqual(names(), [])
    }

    func testMoreBytesThanSizeFailsAndCleansUp() throws {
        let ch = push(name: "big.bin", size: 10, id: "m")
        ch.feed(Data(count: 11))
        waitUntil("failure") { done(ch) != nil && ch.cancelled }
        XCTAssertEqual(done(ch)?.ok, false)
        XCTAssertEqual(names(), [])
        waitUntil("failed state") { if case .failed = transfer("m/0")?.state { return true }; return false }
    }

    func testDisconnectMidTransferLeavesNothing() throws {
        let ch = push(name: "half.bin", size: 1000, id: "h")
        ch.feed(Data(count: 400))
        waitUntil("progress") { transfer("h/0")?.state == .active }
        ch.closeFromPhone()
        waitUntil("failed state") { if case .failed = transfer("h/0")?.state { return true }; return false }
        XCTAssertEqual(names(), [], "no part file, no placeholder")
    }

    func testStalledPushTimesOut() throws {
        model.fileTransfers.idleTimeout = 0.3
        let ch = push(name: "stall.bin", size: 100, id: "st")
        ch.feed(Data(count: 10))
        waitUntil("timed out") { self.transfer("st/0")?.state == .failed("Timed out") && ch.cancelled }
        XCTAssertEqual(names(), [])
    }

    func testNotEnoughSpaceIsRefused() throws {
        model.fileTransfers.availableCapacity = { _ in 100 }
        let ch = push(name: "huge.iso", size: 101, id: "s")
        waitUntil("refusal") { done(ch) != nil && ch.cancelled }
        XCTAssertEqual(done(ch)?.ok, false)
        XCTAssertEqual(done(ch)?.message, "Not enough space")
        XCTAssertEqual(names(), [])
    }

    func testAtMostEightConnectionsPerPeer() throws {
        var open: [FakeChannel] = []
        for i in 0..<8 { open.append(push(name: "f\(i)", size: 10, id: "c\(i)")) }
        let extra = push(name: "f9", size: 10, id: "c9")
        waitUntil("refusal") { done(extra) != nil && extra.cancelled }
        XCTAssertEqual(done(extra)?.message, "Too many transfers")
        // Another phone is not affected.
        let other = push(name: "o", size: 1, id: "oo", fp: otherFp)
        other.feed(Data([1]))
        waitUntil("other ok") { done(other)?.ok == true }
        // Finishing one frees a slot.
        open[0].feed(Data(count: 10))
        waitUntil("first done") { done(open[0])?.ok == true }
        waitUntil("slot freed") { self.model.fileTransfers.activeConnections(for: self.phoneFp) == 7 }
        let again = push(name: "f10", size: 1, id: "c10")
        again.feed(Data([1]))
        waitUntil("again ok") { done(again)?.ok == true }
        for ch in open.dropFirst() { ch.closeFromPhone() }
    }

    func testPhoneCancelOnControlConnectionDiscards() throws {
        let p = connectPhone()
        let ch = push(name: "c.bin", size: 1000, id: "pc")
        ch.feed(Data(count: 10))
        waitUntil("active") { transfer("pc/0")?.state == .active }
        // A different phone cannot cancel it.
        model.ingest(BounceMessage(type: "file_cancel", id: "pc", index: 0), peer: peer(otherFp))
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(ch.cancelled)
        model.ingest(BounceMessage(type: "file_cancel", id: "pc", index: 0), peer: p)
        waitUntil("cancelled") { transfer("pc/0")?.state == .cancelled && ch.cancelled }
        XCTAssertEqual(names(), [])
    }

    func testMacCancelTransfer() throws {
        let ch = push(name: "c.bin", size: 1000, id: "mc")
        ch.feed(Data(count: 10))
        waitUntil("active") { transfer("mc/0")?.state == .active }
        model.cancelTransfer("mc/0")
        waitUntil("cancelled") { transfer("mc/0")?.state == .cancelled && ch.cancelled }
        XCTAssertEqual(names(), [])
    }

    func testProgressIsPublishedOnMain() throws {
        let body = random(2_000_000)
        let ch = push(name: "p.bin", size: Int64(body.count), id: "pg")
        var seen: [Int64] = []
        let sub = model.$transfers.sink { list in
            XCTAssertTrue(Thread.isMainThread)
            if let t = list.first(where: { $0.id == "pg/0" }) { seen.append(t.transferred) }
        }
        ch.feed(body)
        waitUntil("done") { done(ch)?.ok == true && self.transfer("pg/0")?.transferred == Int64(body.count) }
        sub.cancel()
        XCTAssertEqual(seen.last, Int64(body.count))
    }

    // MARK: Serve (Mac → phone)

    func testOfferThenFetchServesBytes() throws {
        let p = connectPhone()
        let body = random(700_000)
        let src = try tempFile("report.pdf", body)
        model.sendFiles([src], to: "p1")
        let t = try XCTUnwrap(model.transfers.first)
        XCTAssertEqual(t.direction, .toPhone)
        XCTAssertEqual(t.state, .queued)
        XCTAssertEqual(t.size, Int64(body.count))
        XCTAssertEqual(t.name, "report.pdf")
        let offerID = String(t.id.split(separator: "/")[0])
        _ = p

        let ch = fetch(id: offerID, index: 0)
        waitUntil("all bytes") { ch.sentBody.count == body.count }
        XCTAssertEqual(ch.sentLines.first?.type, "file_data")
        XCTAssertEqual(ch.sentLines.first?.size, Int64(body.count))
        XCTAssertEqual(ch.sentBody, body)
        ch.feed(BounceMessage(type: "file_done", ok: true).encodedLine())
        waitUntil("done") { if case .done = self.transfer(t.id)?.state { return true }; return false }
        waitUntil("closed") { ch.cancelled }

        // Served once: a second fetch is unknown.
        let again = fetch(id: offerID, index: 0)
        waitUntil("refusal") { done(again) != nil && again.cancelled }
        XCTAssertEqual(done(again)?.message, "Unknown file")
    }

    func testFetchUnknownIdOrIndex() throws {
        _ = connectPhone()
        let src = try tempFile("a.txt", Data("hi".utf8))
        model.sendFiles([src], to: "p1")
        let offerID = String(try XCTUnwrap(model.transfers.first).id.split(separator: "/")[0])
        for (id, index) in [("nope", 0), (offerID, 1), (offerID, -1)] {
            let ch = fetch(id: id, index: index)
            waitUntil("refusal") { done(ch) != nil && ch.cancelled }
            XCTAssertEqual(done(ch)?.ok, false)
            XCTAssertEqual(done(ch)?.message, "Unknown file")
            XCTAssertEqual(ch.sentLines.count, 1, "no file_data")
        }
    }

    func testFetchFromAnotherPhoneIsUnknown() throws {
        _ = connectPhone()
        let src = try tempFile("secret.txt", Data("s3cret".utf8))
        model.sendFiles([src], to: "p1")
        let offerID = String(try XCTUnwrap(model.transfers.first).id.split(separator: "/")[0])
        let ch = fetch(id: offerID, index: 0, fp: otherFp)
        waitUntil("refusal") { done(ch) != nil && ch.cancelled }
        XCTAssertEqual(done(ch)?.message, "Unknown file")
        XCTAssertFalse(ch.sent.contains(Data("s3cret".utf8)))
        // The right phone still can.
        let ok = fetch(id: offerID, index: 0)
        waitUntil("bytes") { ok.sentBody == Data("s3cret".utf8) }
    }

    func testOfferExpiresAfterTenMinutes() throws {
        XCTAssertEqual(model.fileTransfers.offerLifetime, 600)
        _ = connectPhone()
        var now = Date()
        model.fileTransfers.now = { now }
        let src = try tempFile("a.txt", Data("hi".utf8))
        model.sendFiles([src], to: "p1")
        let offerID = String(try XCTUnwrap(model.transfers.first).id.split(separator: "/")[0])
        now = now.addingTimeInterval(601)
        let ch = fetch(id: offerID, index: 0)
        waitUntil("refusal") { done(ch) != nil && ch.cancelled }
        XCTAssertEqual(done(ch)?.message, "Unknown file")
    }

    func testFetchPhoneRefusesMidway() throws {
        _ = connectPhone()
        let src = try tempFile("a.bin", random(3_000_000))
        model.sendFiles([src], to: "p1")
        let t = try XCTUnwrap(model.transfers.first)
        let ch = fetch(id: String(t.id.split(separator: "/")[0]), index: 0)
        waitUntil("some bytes") { ch.sentBody.count > 0 }
        ch.feed(BounceMessage(type: "file_done", ok: false, message: "Not enough space").encodedLine())
        waitUntil("failed") { self.transfer(t.id)?.state == .failed("Not enough space") && ch.cancelled }
    }

    func testFetchTimeoutAfterFileDataSendsNoFileDoneIntoTheStream() throws {
        _ = connectPhone()
        model.fileTransfers.idleTimeout = 0.3
        let body = random(1000)
        let src = try tempFile("a.bin", body)
        model.sendFiles([src], to: "p1")
        let t = try XCTUnwrap(model.transfers.first)
        let ch = fetch(id: String(t.id.split(separator: "/")[0]), index: 0)
        waitUntil("bytes") { ch.sentBody.count == body.count }
        // The phone never confirms: the job times out after file_data was sent.
        waitUntil("timed out") { self.transfer(t.id)?.state == .failed("Timed out") && ch.cancelled }
        XCTAssertEqual(ch.sentBody, body, "no file_done line may follow the raw bytes")
        XCTAssertEqual(ch.sentLines.filter { $0.type == "file_done" }.count, 0)
    }

    func testFetchPhoneClosesWithoutConfirming() throws {
        _ = connectPhone()
        let src = try tempFile("a.bin", random(1000))
        model.sendFiles([src], to: "p1")
        let t = try XCTUnwrap(model.transfers.first)
        let ch = fetch(id: String(t.id.split(separator: "/")[0]), index: 0)
        waitUntil("bytes") { ch.sentBody.count == 1000 }
        ch.closeFromPhone()
        waitUntil("failed") { if case .failed = self.transfer(t.id)?.state { return true }; return false }
    }

    func testCancelQueuedOfferMakesItUnknown() throws {
        _ = connectPhone()
        let src = try tempFile("a.txt", Data("hi".utf8))
        model.sendFiles([src], to: "p1")
        let t = try XCTUnwrap(model.transfers.first)
        model.cancelTransfer(t.id)
        XCTAssertEqual(transfer(t.id)?.state, .cancelled)
        let ch = fetch(id: String(t.id.split(separator: "/")[0]), index: 0)
        waitUntil("refusal") { done(ch) != nil }
        XCTAssertEqual(done(ch)?.message, "Unknown file")
    }

    func testSendFilesToDisconnectedPhoneDoesNothing() throws {
        let src = try tempFile("a.txt", Data("hi".utf8))
        model.sendFiles([src], to: "p1")
        XCTAssertTrue(model.transfers.isEmpty)
    }

    func testForgetCancelsTransfers() throws {
        let ch = push(name: "c.bin", size: 1000, id: "fg")
        ch.feed(Data(count: 10))
        waitUntil("active") { transfer("fg/0")?.state == .active }
        model.forget("p1")
        waitUntil("closed") { ch.cancelled }
        XCTAssertEqual(names(), [])
    }

    // MARK: Fix round 1

    func testStopCleansUpSynchronously() throws {
        let ch = push(name: "quit.bin", size: 1000, id: "q")
        ch.feed(Data(count: 10))
        waitUntil("part file and placeholder exist") { self.transfer("q/0")?.transferred == 10 && self.names().count == 2 }
        model.stop()
        XCTAssertEqual(names(), [], "no part file and no placeholder right after stop(), without waiting")
        XCTAssertTrue(ch.cancelled)
    }

    func testPartFileNamePattern() {
        XCTAssertTrue(FileTransferManager.isPartFileName(".photo.jpg.0a1b2c3d.part"))
        XCTAssertTrue(FileTransferManager.isPartFileName(".a b (1).pdf.deadbeef.part"))
        XCTAssertFalse(FileTransferManager.isPartFileName("photo.jpg.0a1b2c3d.part"), "not hidden")
        XCTAssertFalse(FileTransferManager.isPartFileName(".photo.jpg.0A1B2C3D.part"), "upper-case hex")
        XCTAssertFalse(FileTransferManager.isPartFileName(".photo.jpg.0a1b2c3.part"), "7 hex")
        XCTAssertFalse(FileTransferManager.isPartFileName(".notes.part"))
        XCTAssertFalse(FileTransferManager.isPartFileName("..deadbeef.part"), "empty name")
        XCTAssertFalse(FileTransferManager.isPartFileName(".x.deadbeef.part.txt"))
    }

    func testSweepRemovesOnlyOurStaleHiddenParts() throws {
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        for name in [".a.bin.0a1b2c3d.part", ".notes.part", "a.bin", "b.0a1b2c3d.part", ".dir.0a1b2c3d.part.keep"] {
            FileManager.default.createFile(atPath: downloads.appendingPathComponent(name).path, contents: Data())
        }
        // A directory and a symlink with our pattern are not regular files: left alone.
        try FileManager.default.createDirectory(at: downloads.appendingPathComponent(".d.bin.11111111.part"),
                                                withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: downloads.appendingPathComponent(".l.bin.22222222.part").path,
                                                   withDestinationPath: "/etc/hosts")
        // Created after the cut-off: a transfer in progress, kept.
        let cutoff = Date()
        Thread.sleep(forTimeInterval: 0.05)
        FileManager.default.createFile(atPath: downloads.appendingPathComponent(".new.bin.33333333.part").path, contents: Data())

        let removed = model.fileTransfers.sweepStaleParts(createdBefore: cutoff)
        XCTAssertEqual(removed, [".a.bin.0a1b2c3d.part"])
        XCTAssertEqual(names(), [".d.bin.11111111.part", ".dir.0a1b2c3d.part.keep", ".l.bin.22222222.part",
                                 ".new.bin.33333333.part", ".notes.part", "a.bin", "b.0a1b2c3d.part"])
    }

    func testFreeSpaceCountsPushesInProgress() throws {
        model.fileTransfers.availableCapacity = { _ in 150 }
        let a = push(name: "a.bin", size: 100, id: "ra")
        waitUntil("a active") { self.names().count == 2 }
        let b = push(name: "b.bin", size: 100, id: "rb")
        waitUntil("b refused") { done(b) != nil }
        XCTAssertEqual(done(b)?.message, "Not enough space", "100 of 150 bytes are promised to a.bin")
        let small = push(name: "c.bin", size: 50, id: "rc")
        small.feed(Data(count: 50))
        waitUntil("c fits") { done(small)?.ok == true }
        a.feed(Data(count: 100))
        waitUntil("a done") { done(a)?.ok == true }
        waitUntil("reservation released") { self.transfer("ra/0")?.state.isFinished == true }
        let d = push(name: "d.bin", size: 100, id: "rd")
        d.feed(Data(count: 100))
        waitUntil("d accepted once a.bin ended") { done(d)?.ok == true }
    }

    func testUnknownCapacityAllowsPush() throws {
        model.fileTransfers.availableCapacity = { _ in nil }
        let ch = push(name: "u.bin", size: 5)
        ch.feed(Data(count: 5))
        waitUntil("ok") { done(ch)?.ok == true }
    }

    func testCapacityIsReadFresh() throws {
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        XCTAssertNotNil(FileTransferManager.importantUsageCapacity(downloads))
    }

    func testMacCancelNotifiesPhoneOnlyIfCancelled() throws {
        _ = connectPhone()
        var told: [String] = []
        model.fileTransfers.onCancelledByMac = { told.append($0.id) }
        // Queued offer: cancelled at once, phone told.
        let src = try tempFile("a.txt", Data("hi".utf8))
        model.sendFiles([src], to: "p1")
        let queued = try XCTUnwrap(model.transfers.first).id
        model.cancelTransfer(queued)
        XCTAssertEqual(told, [queued])
        // Running push: told once it has ended cancelled.
        let ch = push(name: "r.bin", size: 1000, id: "run")
        ch.feed(Data(count: 10))
        waitUntil("active") { self.transfer("run/0")?.transferred == 10 }
        model.cancelTransfer("run/0")
        waitUntil("cancelled") { self.transfer("run/0")?.state == .cancelled }
        XCTAssertEqual(told, [queued, "run/0"])
        // Cancel racing completion: whatever wins, the phone is told iff the row ended cancelled.
        for i in 0..<20 {
            let id = "race\(i)"
            let r = push(name: "race.bin", size: 3, id: id)
            r.feed(Data([1, 2, 3]))
            model.cancelTransfer("\(id)/0")
            waitUntil("ended") { self.transfer("\(id)/0")?.state.isFinished == true && r.cancelled }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            XCTAssertEqual(told.contains("\(id)/0"), transfer("\(id)/0")?.state == .cancelled, id)
            if case .done = transfer("\(id)/0")?.state { XCTAssertEqual(done(r)?.ok, true) }
        }
    }

    func testFoldersAreSkippedWithStatus() throws {
        _ = connectPhone()
        let folder = root.appendingPathComponent("src/folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try tempFile("a.txt", Data("hi".utf8))
        model.sendFiles([folder, file], to: "p1")
        XCTAssertEqual(model.transfers.map(\.name), ["a.txt"])
        XCTAssertEqual(model.commandStatus, "Skipped 1 folder (send files, not folders)")
        model.sendFiles([folder, folder], to: "p1")
        XCTAssertEqual(model.transfers.count, 1)
        XCTAssertEqual(model.commandStatus, "Skipped 2 folders (send files, not folders)")
    }

    func testFileTransferIdIsOfferAndIndex() {
        let t = FileTransfer(offerID: "abc", index: 2, name: "n", size: 1, direction: .toMac, phoneID: "p")
        XCTAssertEqual(t.id, "abc/2")
    }
}
