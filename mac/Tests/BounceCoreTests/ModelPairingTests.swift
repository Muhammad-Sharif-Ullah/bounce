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

    func testCodePairNeedsBothConfirmations() throws {
        let model = makeModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        model.ingest(BounceMessage(type: "pair", device: "Pixel", deviceId: "d1", mode: "code"), peer: peer)
        let pending = try XCTUnwrap(model.pendingCode)
        XCTAssertEqual(pending.peerID, peer.id)
        XCTAssertEqual(pending.code, Pairing.code(macFingerprint: model.pairing!.macFingerprint, phoneFingerprint: phoneFp))
        XCTAssertEqual(pending.name, "Pixel")

        // A second phone cannot take over the pending code.
        let intruder = Peer(host: "h2", fingerprint: Data(64..<96))
        model.ingest(BounceMessage(type: "pair", device: "Evil", deviceId: "d9", mode: "code"), peer: intruder)
        XCTAssertEqual(model.pendingCode?.peerID, peer.id)

        model.confirmCode(peerID: pending.peerID, code: pending.code)
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
        // pair_confirm from another connection does not count.
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: intruder)
        XCTAssertFalse(model.trust.isTrusted(phoneFp))
        model.ingest(BounceMessage(type: "pair_confirm", ok: true), peer: peer)
        XCTAssertTrue(model.trust.isTrusted(phoneFp))
        XCTAssertNil(model.pendingCode)
        XCTAssertNil(model.pairing)
        XCTAssertEqual(model.phone("d1")?.name, "Pixel")
    }

    func testRejectCodeStoresNothing() throws {
        let model = makeModel()
        model.openPairing()
        let peer = Peer(host: "h", fingerprint: phoneFp)
        model.ingest(BounceMessage(type: "pair", device: "Pixel", deviceId: "d1", mode: "code"), peer: peer)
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
        let model = makeModel()
        model.openPairing()
        let phoneA = Peer(host: "a", fingerprint: phoneFp)
        model.ingest(BounceMessage(type: "pair", device: "Pixel", deviceId: "d1", mode: "code"), peer: phoneA)
        let rendered = try XCTUnwrap(model.pendingCode)     // what the dialog shows

        // A cancels, the attacker grabs the slot before the user clicks.
        model.ingest(BounceMessage(type: "pair_confirm", ok: false), peer: phoneA)
        let attackerFp = Data(64..<96)
        let attacker = Peer(host: "evil", fingerprint: attackerFp)
        model.ingest(BounceMessage(type: "pair", device: "Pixel", deviceId: "d1", mode: "code"), peer: attacker)
        let current = try XCTUnwrap(model.pendingCode)
        XCTAssertEqual(current.peerID, attacker.id)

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
        let model = makeModel()
        model.openPairing(duration: 0.2)
        model.ingest(BounceMessage(type: "pair", device: "Pixel", deviceId: "d1", mode: "code"),
                     peer: Peer(host: "h", fingerprint: phoneFp))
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
