import XCTest
@testable import BounceCore

final class PairingSessionTests: XCTestCase {
    let macFp = Data(0..<32), phoneFp = Data(32..<64), otherFp = Data(64..<96)
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func proof(_ s: PairingSession, phone: Data) -> Data {
        Pairing.proof(secret: s.secret, macFingerprint: macFp, phoneFingerprint: phone)
    }

    func testSecretIsSixteenRandomBytesAndWindowIs120s() {
        let a = PairingSession(macFingerprint: macFp, now: t0)
        let b = PairingSession(macFingerprint: macFp, now: t0)
        XCTAssertEqual(a.secret.count, 16)
        XCTAssertNotEqual(a.secret, b.secret)
        XCTAssertEqual(a.expiresAt, t0.addingTimeInterval(120))
        XCTAssertTrue(a.isOpen(at: t0.addingTimeInterval(119)))
        XCTAssertFalse(a.isOpen(at: t0.addingTimeInterval(120)))
    }

    func testQRProofAcceptedOnce() {   // testProofIsSingleUse
        let s = PairingSession(macFingerprint: macFp, now: t0)
        let p = proof(s, phone: phoneFp)
        XCTAssertTrue(s.acceptQR(proof: p, phoneFingerprint: phoneFp, at: t0.addingTimeInterval(1)))
        XCTAssertFalse(s.acceptQR(proof: p, phoneFingerprint: phoneFp, at: t0.addingTimeInterval(2)))
        XCTAssertFalse(s.isOpen(at: t0.addingTimeInterval(2)), "a successful pair ends the session")
    }

    func testProofBoundToPhoneFingerprint() {
        let s = PairingSession(macFingerprint: macFp, now: t0)
        XCTAssertFalse(s.acceptQR(proof: proof(s, phone: phoneFp), phoneFingerprint: otherFp, at: t0))
        // A failed attempt does not burn the secret.
        XCTAssertTrue(s.acceptQR(proof: proof(s, phone: otherFp), phoneFingerprint: otherFp, at: t0))
    }

    func testWrongSecretRejected() {
        let s = PairingSession(macFingerprint: macFp, now: t0)
        let wrong = Pairing.proof(secret: Data(repeating: 0x11, count: 16), macFingerprint: macFp, phoneFingerprint: phoneFp)
        XCTAssertFalse(s.acceptQR(proof: wrong, phoneFingerprint: phoneFp, at: t0))
        XCTAssertFalse(s.acceptQR(proof: Data(), phoneFingerprint: phoneFp, at: t0))
        XCTAssertFalse(s.acceptQR(proof: proof(s, phone: phoneFp).prefix(31), phoneFingerprint: phoneFp, at: t0))
    }

    func testExpiredSessionRejectsProof() {
        let s = PairingSession(macFingerprint: macFp, now: t0)
        let later = t0.addingTimeInterval(121)
        XCTAssertFalse(s.acceptQR(proof: proof(s, phone: phoneFp), phoneFingerprint: phoneFp, at: later))
        XCTAssertFalse(s.isOpen(at: later))
    }

    func testCodeMatchesVector() {
        XCTAssertEqual(PairingSession(macFingerprint: macFp).code(for: phoneFp), "268257")
    }

    func testCodePairingNeedsBothConfirmations() {
        let s = PairingSession(macFingerprint: macFp)
        XCTAssertFalse(s.confirm(phoneFingerprint: phoneFp, side: .mac))
        XCTAssertFalse(s.confirm(phoneFingerprint: otherFp, side: .phone), "confirmations are per phone")
        XCTAssertTrue(s.confirm(phoneFingerprint: phoneFp, side: .phone))
        XCTAssertFalse(s.isOpen(), "a successful pair ends the session")
        XCTAssertFalse(s.confirm(phoneFingerprint: phoneFp, side: .phone), "single use")

        let e = PairingSession(macFingerprint: macFp, now: t0)
        XCTAssertFalse(e.confirm(phoneFingerprint: phoneFp, side: .mac, at: t0))
        XCTAssertFalse(e.confirm(phoneFingerprint: phoneFp, side: .phone, at: t0.addingTimeInterval(121)))
    }

    func testCancelClearsConfirmations() {
        let s = PairingSession(macFingerprint: macFp)
        XCTAssertFalse(s.confirm(phoneFingerprint: phoneFp, side: .phone))
        s.cancel(phoneFingerprint: phoneFp)
        XCTAssertFalse(s.confirm(phoneFingerprint: phoneFp, side: .mac))
        XCTAssertTrue(s.confirm(phoneFingerprint: phoneFp, side: .phone))
    }
}
