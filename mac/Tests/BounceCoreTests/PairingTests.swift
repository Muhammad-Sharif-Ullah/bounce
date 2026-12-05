import XCTest
@testable import BounceCore

final class PairingTests: XCTestCase {
    let mac = Data(0..<32), phone = Data(32..<64), s = Data(repeating: 0x11, count: 16)
    let vMac = Data(repeating: 0x01, count: 32), vPhone = Data(repeating: 0x02, count: 32)
    let np = Data(repeating: 0x03, count: 16), nm = Data(repeating: 0x04, count: 16)

    /// Shared vector (same constant in Android's PairingTest), computed independently with
    /// python3 hashlib over "bounce-pair-v2" || 32x01 || 32x02 || 16x03 || 16x04.
    func testCode() {
        XCTAssertEqual(Pairing.code(macFingerprint: vMac, phoneFingerprint: vPhone, phoneNonce: np, macNonce: nm), "809176")
    }
    func testCodeDependsOnEveryInput() {
        let base = Pairing.code(macFingerprint: vMac, phoneFingerprint: vPhone, phoneNonce: np, macNonce: nm)
        func flipped(_ d: Data) -> Data { var c = d; c[c.startIndex] ^= 0x80; return c }
        XCTAssertNotEqual(Pairing.code(macFingerprint: flipped(vMac), phoneFingerprint: vPhone, phoneNonce: np, macNonce: nm), base)
        XCTAssertNotEqual(Pairing.code(macFingerprint: vMac, phoneFingerprint: flipped(vPhone), phoneNonce: np, macNonce: nm), base)
        XCTAssertNotEqual(Pairing.code(macFingerprint: vMac, phoneFingerprint: vPhone, phoneNonce: flipped(np), macNonce: nm), base)
        XCTAssertNotEqual(Pairing.code(macFingerprint: vMac, phoneFingerprint: vPhone, phoneNonce: np, macNonce: flipped(nm)), base)
    }
    /// Shared vector: base64url(SHA-256(16x03)), the same constant on Android.
    func testCommitment() {
        XCTAssertEqual(Pairing.base64url(Pairing.commitment(nonce: np)), "Y5n22GOwj0ZSs0LC4TULTAHikTMtnYTYS1db9ycol9I")
    }
    func testStrictBase64urlForCommitAndNonce() {
        XCTAssertEqual(Pairing.fromBase64urlStrict("AwMDAwMDAwMDAwMDAwMDAw", byteCount: 16), np)
        XCTAssertEqual(Pairing.fromBase64urlStrict("Y5n22GOwj0ZSs0LC4TULTAHikTMtnYTYS1db9ycol9I", byteCount: 32),
                       Pairing.commitment(nonce: np))
        XCTAssertNil(Pairing.fromBase64urlStrict("AwMDAwMDAwMDAwMDAwMDAw==", byteCount: 16), "padding")
        XCTAssertNil(Pairing.fromBase64urlStrict("AwMDAwMDAwMDAwMDAwMDA+", byteCount: 16), "standard alphabet +")
        XCTAssertNil(Pairing.fromBase64urlStrict("AwMDAwMDAwMDAwMDAwMDA/", byteCount: 16), "standard alphabet /")
        XCTAssertNil(Pairing.fromBase64urlStrict("AwMDAwMDAwMDAwMDAwMD", byteCount: 16), "short")
        XCTAssertNil(Pairing.fromBase64urlStrict("AwMDAwMDAwMDAwMDAwMDAwM", byteCount: 16), "long")
        XCTAssertNil(Pairing.fromBase64urlStrict("AwMDAwMDAwMDAwMDAwMDAx", byteCount: 16), "non-canonical trailing bits")
        XCTAssertNil(Pairing.fromBase64urlStrict("AwMDAwMDAwMDAwMDAwMD Aw", byteCount: 16), "whitespace")
        XCTAssertNil(Pairing.fromBase64urlStrict("AwMDAwMDAwMDAwMDAwMDAw", byteCount: 32), "wrong size")
    }
    func testNonceIsSixteenRandomBytes() {
        let a = Pairing.newNonce(), b = Pairing.newNonce()
        XCTAssertEqual(a.count, 16)
        XCTAssertNotEqual(a, b)
    }
    func testProof() { XCTAssertEqual(Pairing.hex(Pairing.proof(secret: s, macFingerprint: mac, phoneFingerprint: phone)),
        "9859f4fb7354b7e5ea3de4c7444b43e6a3738389052995c3d7c4bef956d39282") }
    func testPrefix() { XCTAssertEqual(Pairing.hexPrefix(mac), "0001020304050607") }
    func testBase64url() {
        XCTAssertEqual(Pairing.base64url(mac), "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        XCTAssertEqual(Pairing.fromBase64url("EREREREREREREREREREREQ"), s)
    }
    func testURL() {
        let u = PairingURL(name: "Studio Mac", hosts: ["192.168.1.5", "10.0.0.2"], port: 8765, fingerprint: mac, secret: s)
        XCTAssertEqual(u.string, "bounce://pair?v=2&n=Studio%20Mac&h=192.168.1.5,10.0.0.2&p=8765&fp=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8&s=EREREREREREREREREREREQ")
    }
    func testQRHostsKeepOnlyPrivateIPv4() {
        XCTAssertEqual(PairingURL.qrHosts([
            "192.168.1.5", "100.101.102.103", "8.8.8.8", "10.0.0.2", "172.16.0.1", "172.31.255.255",
            "172.32.0.1", "172.15.0.1", "169.254.1.1", "127.0.0.1", "fd00::1", "192.168.1.5", "192.169.0.1",
            "10.0.0", "10.0.0.256", "mac.local",
        ]), ["192.168.1.5", "10.0.0.2", "172.16.0.1", "172.31.255.255"])
    }
    func testQRHostsCapAtEight() {
        let all = (1...12).map { "10.0.0.\($0)" }
        XCTAssertEqual(PairingURL.qrHosts(all), Array(all.prefix(8)))
    }
}
