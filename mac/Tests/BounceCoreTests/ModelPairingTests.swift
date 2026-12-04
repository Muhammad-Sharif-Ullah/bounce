import Combine
import XCTest
@testable import BounceCore

/// Model-level pairing with an injected identity and trust store in a temp directory. The server
/// is never started: messages are fed to `ingest` directly, sends go nowhere.
final class ModelPairingTests: XCTestCase {
    var root: URL!
    var trustURL: URL!
    let phoneFp = Data(32..<64)

    override func setUpWithError() throws {
        root = try makeTempDir()
        trustURL = root.appendingPathComponent("trusted-phones.json")
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func makeModel() -> BounceModel {
        BounceModel(port: 18799, identityDirectory: root.appendingPathComponent("identity"), trustURL: trustURL)
    }

    private func qrPair(_ model: BounceModel, fp: Data, deviceId: String, peer: Peer? = nil) throws -> Peer {
        let session = try XCTUnwrap(model.pairing)
        let proof = Pairing.proof(secret: session.secret, macFingerprint: session.macFingerprint, phoneFingerprint: fp)
        let peer = peer ?? Peer(host: "10.0.0.5", fingerprint: fp)
        model.ingest(BounceMessage(type: "pair", device: "Pixel 9", deviceId: deviceId,
                                   mode: "qr", proof: Pairing.base64url(proof)), peer: peer)
        return peer
    }

    /// Pairing messages the model sends, captured through its test hook.
    private var sent: [(message: BounceMessage, to: UUID)] = []

    private func makeObservedModel() -> BounceModel {
        let model = makeModel()
        model.onPairingSend = { [unowned self] message, peerID in self.sent.append((message, peerID)) }
        return model
    }

    private func sentTo(_ peer: Peer) -> [BounceMessage] { sent.filter { $0.to == peer.id }.map(\.message) }

    /// Step 1 of code pairing: `pair` with the commitment to a fresh phone nonce. Returns Np.
    @discardableResult
    private func sendCommit(_ model: BounceModel, _ peer: Peer, device: String = "Pixel", deviceId: String = "d1",
                            np: Data = Pairing.newNonce()) -> Data {
        model.ingest(BounceMessage(type: "pair", device: device, deviceId: deviceId, mode: "code",
                                   commit: Pairing.base64url(Pairing.commitment(nonce: np))), peer: peer)
        return np
    }

    /// The Mac nonce carried by the newest `pair_code` sent to `peer`.
    private func macNonce(sentTo peer: Peer) throws -> Data {
        let reply = try XCTUnwrap(sentTo(peer).last { $0.type == "pair_code" })
        return try XCTUnwrap(reply.nonce.flatMap(Pairing.fromBase64url))
    }

    /// Steps 1–3: commit, read Nm from `pair_code`, reveal Np. Returns both nonces.
    @discardableResult
    private func codePair(_ model: BounceModel, _ peer: Peer, device: String = "Pixel",
                          deviceId: String = "d1", np: Data = Pairing.newNonce()) throws -> (np: Data, nm: Data) {
        sendCommit(model, peer, device: device, deviceId: deviceId, np: np)
        let nm = try macNonce(sentTo: peer)
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(np)), peer: peer)
        return (np, nm)
    }

    private func failed(_ peer: Peer) -> Bool {
        sentTo(peer).contains { $0.type == "paired" && $0.ok == false }
    }

    /// A phone (or MITM) that commits, gets `pair_code` and closes without revealing.
    private func commitThenClose(_ model: BounceModel, host: String) -> Peer {
        let peer = Peer(host: host, fingerprint: Data(repeating: 0x77, count: 32))
        sendCommit(model, peer)
        XCTAssertTrue(sentTo(peer).contains { $0.type == "pair_code" }, host)
        model.connectionClosed(peer.id)
        return peer
    }

    // MARK: - Failed-attempt limit (silent grinding on the Mac leg)

    func testThreeSilentAbortsEndTheWindow() throws {
        let model = makeObservedModel()
        model.openPairing()
        let session = try XCTUnwrap(model.pairing)

        _ = commitThenClose(model, host: "m1")
        XCTAssertEqual(session.failedCodeAttempts, 1)
        XCTAssertNotNil(model.pairing)
        _ = commitThenClose(model, host: "m2")
        XCTAssertEqual(session.failedCodeAttempts, 2)
        XCTAssertNotNil(model.pairing)
        XCTAssertTrue(model.isPairingOpenForServer())
        let third = commitThenClose(model, host: "m3")
        XCTAssertEqual(session.failedCodeAttempts, 3)
        XCTAssertTrue(sentTo(third).contains { $0.message == BounceModel.codeLockoutMessage })

        // The window is closed and refuses any later pair.
        XCTAssertNil(model.pairing)
        XCTAssertNil(model.pendingCode)
        XCTAssertFalse(model.isPairingOpenForServer())
        XCTAssertFalse(session.isOpen())
        let late = Peer(host: "late", fingerprint: phoneFp)
        sendCommit(model, late)
        XCTAssertTrue(failed(late))
        XCTAssertFalse(sentTo(late).contains { $0.type == "pair_code" })
    }

    func testEveryUnsuccessfulAttemptCounts() throws {
        let model = makeObservedModel()
        model.openPairing()
        let session = try XCTUnwrap(model.pairing)
        // Bad reveal.
        let a = Peer(host: "a", fingerprint: phoneFp)
        sendCommit(model, a)
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(Pairing.newNonce())), peer: a)
        XCTAssertEqual(session.failedCodeAttempts, 1)
        // Mac rejects the code.
        let b = Peer(host: "b", fingerprint: phoneFp)
        try codePair(model, b)
        model.rejectCode(peerID: b.id)
        XCTAssertEqual(session.failedCodeAttempts, 2)
        // Confirm before reveal: the third failure ends the window and that phone is told why.
        let c = Peer(host: "c", fingerprint: phoneFp)
        sendCommit(model, c)
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: c)
        XCTAssertNil(model.pairing)
        XCTAssertTrue(sentTo(c).contains { $0.type == "paired" && $0.ok == false && $0.message == BounceModel.codeLockoutMessage })
    }

    func testDuplicatePairAndPhoneCancelCount() throws {
        let model = makeObservedModel()
        model.openPairing()
        let session = try XCTUnwrap(model.pairing)
        let a = Peer(host: "a", fingerprint: phoneFp)
        sendCommit(model, a)
        sendCommit(model, a)                           // duplicate pair
        XCTAssertEqual(session.failedCodeAttempts, 1)
        let b = Peer(host: "b", fingerprint: phoneFp)
        try codePair(model, b)
        model.ingest(BounceMessage(type: "pair_confirm", ok: false), peer: b)
        XCTAssertEqual(session.failedCodeAttempts, 2)
        XCTAssertNotNil(model.pairing)
    }

    func testAttemptsWithoutPairCodeDoNotCount() throws {
        let model = makeObservedModel()
        model.openPairing()
        let session = try XCTUnwrap(model.pairing)
        for host in ["a", "b", "c", "d"] {
            model.ingest(BounceMessage(type: "pair", device: "X", deviceId: "d", mode: "code", commit: "bad"),
                         peer: Peer(host: host, fingerprint: phoneFp))
        }
        XCTAssertEqual(session.failedCodeAttempts, 0)
        XCTAssertNotNil(model.pairing)
    }

    func testLegitimatePairingAfterTwoAbortsSucceeds() throws {
        let model = makeObservedModel()
        model.openPairing()
        _ = commitThenClose(model, host: "m1")
        _ = commitThenClose(model, host: "m2")
        let peer = Peer(host: "h", fingerprint: phoneFp)
        try codePair(model, peer)
        let pending = try XCTUnwrap(model.pendingCode)
        model.confirmCode(peerID: pending.peerID, code: pending.code)
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: peer)
        XCTAssertTrue(model.trust.isTrusted(phoneFp))
    }

    func testLegitimatePairingAfterOneAbortSucceeds() throws {
        let model = makeObservedModel()
        model.openPairing()
        _ = commitThenClose(model, host: "m1")
        let peer = Peer(host: "h", fingerprint: phoneFp)
        try codePair(model, peer)
        let pending = try XCTUnwrap(model.pendingCode)
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: peer)
        model.confirmCode(peerID: pending.peerID, code: pending.code)
        XCTAssertTrue(model.trust.isTrusted(phoneFp))
    }

    func testNewWindowResetsTheCount() throws {
        let model = makeObservedModel()
        model.openPairing()
        for host in ["m1", "m2", "m3"] { _ = commitThenClose(model, host: host) }
        XCTAssertNil(model.pairing)
        model.openPairing()
        XCTAssertEqual(model.pairing?.failedCodeAttempts, 0)
        let peer = Peer(host: "h", fingerprint: phoneFp)
        try codePair(model, peer)
        let pending = try XCTUnwrap(model.pendingCode)
        model.confirmCode(peerID: pending.peerID, code: pending.code)
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: peer)
        XCTAssertTrue(model.trust.isTrusted(phoneFp))
    }

    /// A guessed Mac confirm before the code exists is not remembered.
    func testMacConfirmGuessBeforeRevealDoesNotCount() throws {
        let model = makeObservedModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        let np = sendCommit(model, peer)
        let nm = try macNonce(sentTo: peer)
        let macFp = try XCTUnwrap(model.pairing?.macFingerprint)
        let real = Pairing.code(macFingerprint: macFp, phoneFingerprint: phoneFp, phoneNonce: np, macNonce: nm)
        model.confirmCode(peerID: peer.id, code: real)       // even the right code, before the reveal
        model.confirmCode(peerID: peer.id, code: "000000")
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(np)), peer: peer)
        XCTAssertEqual(model.pendingCode?.code, real)
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: peer)
        XCTAssertFalse(model.trust.isTrusted(phoneFp), "the Mac user has not confirmed the shown code")
        XCTAssertNotNil(model.pendingCode)
        model.confirmCode(peerID: peer.id, code: real)
        XCTAssertTrue(model.trust.isTrusted(phoneFp))
    }

    func testOfflinePairedPhonesListedFromTrustStore() {
        TrustStore(fileURL: trustURL).add(.init(fingerprint: Pairing.hex(phoneFp), name: "Pixel", deviceId: "d1", pairedAt: .now))
        let model = makeModel()
        XCTAssertEqual(model.phones.map(\.id), ["d1"])
        XCTAssertEqual(model.phones.first?.isConnected, false)
        XCTAssertEqual(model.phones.first?.name, "Pixel")
    }

    func testQRPairTrustsPhoneAndEndsSession() throws {
        let model = makeModel()
        model.openPairing()
        XCTAssertTrue(model.isPairingOpenForServer())
        _ = try qrPair(model, fp: phoneFp, deviceId: "d1")
        XCTAssertTrue(model.trust.isTrusted(phoneFp))
        XCTAssertEqual(model.trust.phones.first?.deviceId, "d1")
        XCTAssertNil(model.pairing)
        XCTAssertFalse(model.isPairingOpenForServer())
        XCTAssertEqual(model.phones.map(\.id), ["d1"])
    }

    func testRePairSameDeviceKeepsPhoneIdAndColour() throws {
        TrustStore(fileURL: trustURL).add(.init(fingerprint: "aa", name: "Old", deviceId: "d1", pairedAt: .now))
        TrustStore(fileURL: trustURL).add(.init(fingerprint: "bb", name: "Other", deviceId: "d2", pairedAt: .now))
        let model = makeModel()
        let colour = try XCTUnwrap(model.phone("d1")?.colorIndex)
        model.openPairing()
        _ = try qrPair(model, fp: phoneFp, deviceId: "d1")
        XCTAssertEqual(model.trust.phones.map(\.fingerprint).sorted(), ["bb", Pairing.hex(phoneFp)].sorted())
        XCTAssertEqual(model.phones.filter { $0.id == "d1" }.count, 1)
        XCTAssertEqual(model.phone("d1")?.colorIndex, colour)
    }

    func testQRPairRejectedWhenClosedOrWrongProof() throws {
        let model = makeModel()
        model.openPairing()
        let session = try XCTUnwrap(model.pairing)
        model.ingest(BounceMessage(type: "pair", device: "X", deviceId: "d1", mode: "qr",
                                   proof: Pairing.base64url(Data(repeating: 0, count: 32))),
                     peer: Peer(host: "h", fingerprint: phoneFp))
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
        model.closePairing()
        XCTAssertNil(model.pairing)
        let proof = Pairing.proof(secret: session.secret, macFingerprint: session.macFingerprint, phoneFingerprint: phoneFp)
        model.ingest(BounceMessage(type: "pair", device: "X", deviceId: "d1", mode: "qr", proof: Pairing.base64url(proof)),
                     peer: Peer(host: "h", fingerprint: phoneFp))
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
    }

    func testCodePairHappyPath() throws {
        let model = makeObservedModel()
        model.openPairing()
        let macFp = try XCTUnwrap(model.pairing?.macFingerprint)
        let peer = Peer(host: "h", fingerprint: phoneFp)

        let np = sendCommit(model, peer)
        XCTAssertNil(model.pendingCode, "no code before the phone reveals its nonce")
        let nm = try macNonce(sentTo: peer)
        XCTAssertEqual(nm.count, 16)

        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(np)), peer: peer)
        let pending = try XCTUnwrap(model.pendingCode)
        XCTAssertEqual(pending.peerID, peer.id)
        XCTAssertEqual(pending.code, Pairing.code(macFingerprint: macFp, phoneFingerprint: phoneFp, phoneNonce: np, macNonce: nm))
        XCTAssertEqual(pending.name, "Pixel")

        model.confirmCode(peerID: pending.peerID, code: pending.code)
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: peer)
        XCTAssertTrue(model.trust.isTrusted(phoneFp))
        XCTAssertTrue(sentTo(peer).contains { $0.type == "paired" && $0.ok == true })
        XCTAssertNil(model.pendingCode)
        XCTAssertNil(model.pairing)
        XCTAssertEqual(model.phone("d1")?.name, "Pixel")
    }

    func testMacNonceIsFreshPerAttempt() throws {
        let model = makeObservedModel()
        model.openPairing()
        let a = Peer(host: "a", fingerprint: phoneFp)
        sendCommit(model, a)
        let first = try macNonce(sentTo: a)
        model.ingest(BounceMessage(type: "pair_confirm", ok: false), peer: a)
        XCTAssertTrue(failed(a))
        let b = Peer(host: "b", fingerprint: phoneFp)
        sendCommit(model, b)
        XCTAssertNotEqual(try macNonce(sentTo: b), first)
    }

    /// A second phone sending `pair` while one holds the code slot: both are turned away, the
    /// holder's attempt counts, and the Mac warns. Neither can take over the slot.
    func testSecondPhoneCannotTakeOverPendingCode() throws {
        let model = makeObservedModel()
        model.openPairing()
        let session = try XCTUnwrap(model.pairing)
        let peer = Peer(host: "h", fingerprint: phoneFp)
        let intruder = Peer(host: "h2", fingerprint: Data(64..<96))

        // Pending from `pair` on, before the nonce is revealed.
        let np = sendCommit(model, peer)
        XCTAssertNil(model.pairingWarning)
        sendCommit(model, intruder, device: "Evil", deviceId: "d9")
        XCTAssertTrue(sentTo(intruder).contains { $0.type == "paired" && $0.ok == false && $0.message == BounceModel.codeBusyMessage })
        XCTAssertFalse(sentTo(intruder).contains { $0.type == "pair_code" })
        // The holder is aborted too, and told the same; the attempt counts.
        XCTAssertTrue(sentTo(peer).contains { $0.type == "paired" && $0.ok == false && $0.message == BounceModel.codeBusyMessage })
        XCTAssertEqual(session.failedCodeAttempts, 1)
        XCTAssertEqual(model.pairingWarning, BounceModel.codeSquatWarning)
        XCTAssertNotNil(model.pairing, "the window stays open below the cap")

        // The aborted holder's late reveal shows no code, and the intruder's is refused.
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(np)), peer: peer)
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(Pairing.newNonce())), peer: intruder)
        XCTAssertNil(model.pendingCode)

        // After a reveal, a second phone still aborts the shown code.
        sent.removeAll()
        let again = Peer(host: "h3", fingerprint: phoneFp)
        try codePair(model, again)
        XCTAssertEqual(model.pendingCode?.peerID, again.id)
        sendCommit(model, intruder, device: "Evil", deviceId: "d9")
        XCTAssertTrue(failed(intruder))
        XCTAssertTrue(failed(again))
        XCTAssertNil(model.pendingCode)
        XCTAssertEqual(session.failedCodeAttempts, 2)
        // pair_confirm from either connection does not trust anyone.
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: intruder)
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: again)
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
        XCTAssertFalse(model.trust.isTrusted(intruder.fingerprint))
    }

    /// Squatting counts toward the 3-attempt cap: the third closes the window with the lockout.
    func testSquattingCountsTowardTheCap() throws {
        let model = makeObservedModel()
        model.openPairing()
        _ = commitThenClose(model, host: "m1")
        _ = commitThenClose(model, host: "m2")
        let holder = Peer(host: "h", fingerprint: phoneFp)
        sendCommit(model, holder)
        let intruder = Peer(host: "i", fingerprint: Data(64..<96))
        sendCommit(model, intruder)
        XCTAssertTrue(failed(intruder))
        XCTAssertTrue(sentTo(holder).contains { $0.message == BounceModel.codeLockoutMessage })
        XCTAssertNil(model.pairing)
        XCTAssertEqual(model.pairingEnded, .failed(BounceModel.codeLockoutMessage))
    }

    func testNewWindowClearsTheWarning() throws {
        let model = makeObservedModel()
        model.openPairing()
        sendCommit(model, Peer(host: "a", fingerprint: phoneFp))
        sendCommit(model, Peer(host: "b", fingerprint: Data(64..<96)))
        XCTAssertNotNil(model.pairingWarning)
        model.openPairing()
        XCTAssertNil(model.pairingWarning)
    }

    // MARK: - How the window ended (shown briefly before it closes)

    func testLockoutPublishesFailedEnd() throws {
        let model = makeObservedModel()
        model.openPairing()
        XCTAssertNil(model.pairingEnded)
        for host in ["m1", "m2", "m3"] { _ = commitThenClose(model, host: host) }
        XCTAssertNil(model.pairing)
        XCTAssertEqual(model.pairingEnded, .failed(BounceModel.codeLockoutMessage))
    }

    func testQRPairPublishesPairedEnd() throws {
        let model = makeModel()
        model.openPairing()
        _ = try qrPair(model, fp: phoneFp, deviceId: "d1")
        XCTAssertEqual(model.pairingEnded, .paired(name: "Pixel 9"))
    }

    func testCodePairPublishesPairedEnd() throws {
        let model = makeObservedModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        try codePair(model, peer, device: "Pixel 8a")
        let pending = try XCTUnwrap(model.pendingCode)
        model.confirmCode(peerID: pending.peerID, code: pending.code)
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: peer)
        XCTAssertEqual(model.pairingEnded, .paired(name: "Pixel 8a"))
    }

    func testExpiryPublishesTimedOut() throws {
        let model = makeModel()
        model.openPairing(duration: 0.2)
        let ended = expectation(description: "timed out")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            if model.pairing == nil && model.pairingEnded == .timedOut { ended.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ended], timeout: 3)
    }

    func testClosingOnTheMacAndStopPublishNoEnd() throws {
        let model = makeModel()
        model.openPairing()
        model.closePairing()
        XCTAssertNil(model.pairing)
        XCTAssertNil(model.pairingEnded)
        model.openPairing()
        model.stop()
        XCTAssertNil(model.pairingEnded)
    }

    func testOpeningClearsTheLastEnd() throws {
        let model = makeModel()
        model.openPairing()
        _ = try qrPair(model, fp: phoneFp, deviceId: "d1")
        XCTAssertNotNil(model.pairingEnded)
        model.openPairing()
        XCTAssertNil(model.pairingEnded)
        XCTAssertNotNil(model.pairing)
    }

    /// The window reads the reason when `pairing` turns nil, so it must be set by then.
    func testEndIsSetBeforePairingIsCleared() throws {
        let model = makeObservedModel()
        model.openPairing()
        var seen: [PairingEnd?] = []
        let watch = model.$pairing.dropFirst().sink { value in
            if value == nil { seen.append(model.pairingEnded) }
        }
        defer { watch.cancel() }
        for host in ["m1", "m2", "m3"] { _ = commitThenClose(model, host: host) }
        XCTAssertEqual(seen, [.failed(BounceModel.codeLockoutMessage)])
    }

    // MARK: - QR URL

    func testNoQRURLWithoutAPrivateAddress() {
        let fp = Data(0..<32), s = Data(repeating: 0x11, count: 16)
        XCTAssertNil(BounceModel.qrURL(name: "Mac", hosts: [], port: 8765, fingerprint: fp, secret: s))
        let url = BounceModel.qrURL(name: "Mac", hosts: ["192.168.1.5"], port: 8765, fingerprint: fp, secret: s)
        XCTAssertTrue(url?.contains("h=192.168.1.5") ?? false)
    }

    func testWrongRevealFails() throws {
        let model = makeObservedModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        let np = sendCommit(model, peer)
        var wrong = np
        wrong[wrong.startIndex] ^= 1
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(wrong)), peer: peer)
        XCTAssertTrue(failed(peer))
        XCTAssertEqual(sentTo(peer).last?.message, "Pairing failed")
        XCTAssertNil(model.pendingCode)
        // The slot is free again; the right nonce afterwards does not revive the attempt.
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(np)), peer: peer)
        XCTAssertNil(model.pendingCode)
        XCTAssertNotNil(model.pairing, "a failed attempt leaves the window open")
    }

    func testRevealOfWrongLengthFails() throws {
        let model = makeObservedModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        let np = Data(repeating: 0x03, count: 15)
        sendCommit(model, peer, np: np)   // commits to a 15-byte nonce
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(np)), peer: peer)
        XCTAssertTrue(failed(peer))
        XCTAssertNil(model.pendingCode)
    }

    func testMissingOrMalformedCommitFails() throws {
        let model = makeObservedModel()
        model.openPairing()
        let a = Peer(host: "a", fingerprint: phoneFp)
        model.ingest(BounceMessage(type: "pair", device: "Pixel", deviceId: "d1", mode: "code"), peer: a)
        XCTAssertTrue(failed(a))
        XCTAssertEqual(sentTo(a).last?.message, "Pairing failed")
        XCTAssertFalse(sentTo(a).contains { $0.type == "pair_code" })

        let b = Peer(host: "b", fingerprint: phoneFp)
        model.ingest(BounceMessage(type: "pair", device: "Pixel", deviceId: "d1", mode: "code",
                                   commit: Pairing.base64url(Data(count: 31))), peer: b)
        XCTAssertTrue(failed(b))

        let c = Peer(host: "c", fingerprint: phoneFp)
        model.ingest(BounceMessage(type: "pair", device: "Pixel", deviceId: "d1", mode: "code", commit: "!!!"), peer: c)
        XCTAssertTrue(failed(c))
        XCTAssertNil(model.pendingCode)

        // None of them holds the slot.
        let d = Peer(host: "d", fingerprint: phoneFp)
        try codePair(model, d)
        XCTAssertEqual(model.pendingCode?.peerID, d.id)
    }

    func testNonceBeforePairFails() throws {
        let model = makeObservedModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(Pairing.newNonce())), peer: peer)
        XCTAssertTrue(failed(peer))
        XCTAssertNil(model.pendingCode)
    }

    func testSecondNonceFailsWithoutNewCode() throws {
        let model = makeObservedModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        let (np, _) = try codePair(model, peer)
        let code = try XCTUnwrap(model.pendingCode?.code)
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(np)), peer: peer)
        XCTAssertTrue(failed(peer))
        XCTAssertNil(model.pendingCode, "a repeated reveal ends the attempt; no new code is shown")
        model.confirmCode(peerID: peer.id, code: code)
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: peer)
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
    }

    func testConfirmBeforeNonceFails() throws {
        let model = makeObservedModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        let np = sendCommit(model, peer)
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: peer)
        XCTAssertTrue(failed(peer))
        XCTAssertNil(model.pendingCode)
        // The attempt is gone: a late reveal shows no code.
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(np)), peer: peer)
        XCTAssertNil(model.pendingCode)
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
    }

    func testRejectCodeStoresNothing() throws {
        let model = makeObservedModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        try codePair(model, peer)
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: peer)
        let pending = try XCTUnwrap(model.pendingCode)
        model.rejectCode(peerID: UUID())          // stale/foreign peerID: ignored
        XCTAssertNotNil(model.pendingCode)
        model.rejectCode(peerID: pending.peerID)
        XCTAssertNil(model.pendingCode)
        model.confirmCode(peerID: pending.peerID, code: pending.code)
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
        XCTAssertNotNil(model.pairing, "a rejected code leaves the window open for another try")
    }

    /// The pending slot changes between render and click: the stale confirm must not trust the
    /// phone that took the slot.
    func testStaleConfirmDoesNotTrustNewPendingPhone() throws {
        let model = makeObservedModel()
        let nm = Data(repeating: 0x04, count: 16)
        model.makeNonce = { nm }                             // fixed Mac nonce: codes are predictable
        model.openPairing()
        let macFp = try XCTUnwrap(model.pairing?.macFingerprint)
        let phoneA = Peer(host: "a", fingerprint: phoneFp)
        try codePair(model, phoneA, np: Data(repeating: 0x03, count: 16))
        let rendered = try XCTUnwrap(model.pendingCode)     // what the dialog shows

        // A cancels, the attacker grabs the slot before the user clicks. Its nonce is chosen so its
        // code differs from the rendered one, so every stale combination below is exercised.
        model.ingest(BounceMessage(type: "pair_confirm", ok: false), peer: phoneA)
        let attackerFp = Data(64..<96)
        let attacker = Peer(host: "evil", fingerprint: attackerFp)
        let attackerNp = try XCTUnwrap((0...255).lazy.map { Data(repeating: UInt8($0), count: 16) }.first {
            Pairing.code(macFingerprint: macFp, phoneFingerprint: attackerFp, phoneNonce: $0, macNonce: nm) != rendered.code
        })
        try codePair(model, attacker, np: attackerNp)
        let current = try XCTUnwrap(model.pendingCode)
        XCTAssertEqual(current.peerID, attacker.id)
        XCTAssertNotEqual(current.code, rendered.code)

        model.confirmCode(peerID: rendered.peerID, code: rendered.code)
        model.confirmCode(peerID: current.peerID, code: rendered.code)     // right peer, stale code
        model.confirmCode(peerID: rendered.peerID, code: current.code)     // stale peer, right code
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: attacker)
        XCTAssertFalse(model.trust.isTrusted(attackerFp))
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
        XCTAssertNotNil(model.pairing)
        XCTAssertEqual(model.pendingCode?.peerID, attacker.id)
    }

    func testForgetRemovesTrustAndPhone() throws {
        let model = makeModel()
        model.openPairing()
        _ = try qrPair(model, fp: phoneFp, deviceId: "d1")
        model.forget("d1")
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
        XCTAssertTrue(model.phones.isEmpty)
        XCTAssertTrue(TrustStore(fileURL: trustURL).phones.isEmpty)
    }

    func testPairingExpiresAndClearsState() throws {
        let model = makeObservedModel()
        model.openPairing(duration: 0.2)
        try codePair(model, Peer(host: "h", fingerprint: phoneFp))
        XCTAssertNotNil(model.pendingCode)
        let cleared = expectation(description: "pairing cleared")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            if model.pairing == nil && model.pendingCode == nil { cleared.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [cleared], timeout: 3)
        XCTAssertFalse(model.isPairingOpenForServer())
    }

    func testOpeningPairingReplacesOlderSession() throws {
        let model = makeModel()
        model.openPairing()
        let first = try XCTUnwrap(model.pairing)
        model.openPairing()
        let second = try XCTUnwrap(model.pairing)
        XCTAssertFalse(first === second)
        XCTAssertNotEqual(first.secret, second.secret)
        let stale = Pairing.proof(secret: first.secret, macFingerprint: first.macFingerprint, phoneFingerprint: phoneFp)
        model.ingest(BounceMessage(type: "pair", device: "X", deviceId: "d1", mode: "qr", proof: Pairing.base64url(stale)),
                     peer: Peer(host: "h", fingerprint: phoneFp))
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
    }
}
