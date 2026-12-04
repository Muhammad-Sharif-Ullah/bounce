import XCTest
@testable import BounceCore

final class PairingTests: XCTestCase {
    let mac = Data(0..<32), phone = Data(32..<64), s = Data(repeating: 0x11, count: 16)
    func testCode() { XCTAssertEqual(Pairing.code(macFingerprint: mac, phoneFingerprint: phone), "268257") }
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
