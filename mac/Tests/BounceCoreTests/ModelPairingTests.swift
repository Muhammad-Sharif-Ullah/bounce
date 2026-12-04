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
                          deviceId: String = "d1") throws -> (np: Data, nm: Data) {
        let np = sendCommit(model, peer, device: device, deviceId: deviceId)
        let nm = try macNonce(sentTo: peer)
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(np)), peer: peer)
        return (np, nm)
    }

    private func failed(_ peer: Peer) -> Bool {
        sentTo(peer).contains { $0.type == "paired" && $0.ok == false }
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

    func testSecondPhoneCannotTakeOverPendingCode() throws {
        let model = makeObservedModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        let intruder = Peer(host: "h2", fingerprint: Data(64..<96))

        // Pending from `pair` on, before the nonce is revealed.
        let np = sendCommit(model, peer)
        sendCommit(model, intruder, device: "Evil", deviceId: "d9")
        XCTAssertTrue(failed(intruder))
        XCTAssertFalse(sentTo(intruder).contains { $0.type == "pair_code" })

        // A reveal from the intruder is refused and leaves the first phone's attempt alone.
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(Pairing.newNonce())), peer: intruder)
        XCTAssertNil(model.pendingCode)
        XCTAssertFalse(failed(peer))

        // And after the reveal.
        model.ingest(BounceMessage(type: "pair_nonce", nonce: Pairing.base64url(np)), peer: peer)
        XCTAssertEqual(model.pendingCode?.peerID, peer.id)
        sent.removeAll()
        sendCommit(model, intruder, device: "Evil", deviceId: "d9")
        XCTAssertTrue(failed(intruder))
        // pair_confirm from another connection does not count.
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: intruder)
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
        XCTAssertFalse(model.trust.isTrusted(intruder.fingerprint))
        XCTAssertEqual(model.pendingCode?.peerID, peer.id)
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
        model.openPairing()
        let phoneA = Peer(host: "a", fingerprint: phoneFp)
        try codePair(model, phoneA)
        let rendered = try XCTUnwrap(model.pendingCode)     // what the dialog shows

        // A cancels, the attacker grabs the slot before the user clicks.
        model.ingest(BounceMessage(type: "pair_confirm", ok: false), peer: phoneA)
        let attackerFp = Data(64..<96)
        let attacker = Peer(host: "evil", fingerprint: attackerFp)
        try codePair(model, attacker)
        let current = try XCTUnwrap(model.pendingCode)
        XCTAssertEqual(current.peerID, attacker.id)

        model.confirmCode(peerID: rendered.peerID, code: rendered.code)
        if current.code != rendered.code {
            model.confirmCode(peerID: current.peerID, code: rendered.code)     // right peer, stale code
        }
        model.confirmCode(peerID: rendered.peerID, code: current.code)         // stale peer, right code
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
