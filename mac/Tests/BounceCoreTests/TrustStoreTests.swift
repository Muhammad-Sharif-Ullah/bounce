import XCTest
@testable import BounceCore

final class TrustStoreTests: XCTestCase {
    var root: URL!
    var tmpFile: URL!

    override func setUpWithError() throws {
        root = try makeTempDir()
        tmpFile = root.appendingPathComponent("trusted-phones.json")
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testTrustReplaceSameDeviceId() throws {
        let s = TrustStore(fileURL: tmpFile)
        _ = s.add(.init(fingerprint: "aa", name: "Pixel", deviceId: "d1", pairedAt: .now))
        let old = s.add(.init(fingerprint: "bb", name: "Pixel", deviceId: "d1", pairedAt: .now))
        XCTAssertEqual(old?.fingerprint, "aa"); XCTAssertEqual(s.phones.map(\.fingerprint), ["bb"])
        XCTAssertFalse(s.isTrusted(Data([0xaa])))
        XCTAssertTrue(s.isTrusted(Data([0xbb])))
        XCTAssertEqual(TrustStore(fileURL: tmpFile).phones.count, 1)          // persisted
        XCTAssertEqual(try posixPermissions(tmpFile), 0o600)
    }

    func testReplaceSameFingerprintAndRemove() {
        let s = TrustStore(fileURL: tmpFile)
        XCTAssertNil(s.add(.init(fingerprint: "aa", name: "A", deviceId: nil, pairedAt: .now)))
        XCTAssertNil(s.add(.init(fingerprint: "cc", name: "C", deviceId: nil, pairedAt: .now)))
        XCTAssertEqual(s.add(.init(fingerprint: "aa", name: "A2", deviceId: nil, pairedAt: .now))?.name, "A")
        XCTAssertEqual(s.phones.count, 2)
        s.remove(fingerprint: "aa")
        XCTAssertEqual(s.phones.map(\.fingerprint), ["cc"])
        let other = TrustStore(fileURL: tmpFile)
        XCTAssertEqual(other.phones.map(\.fingerprint), ["cc"])
        _ = s.add(.init(fingerprint: "dd", name: "D", deviceId: nil, pairedAt: .now))
        other.reload()
        XCTAssertEqual(other.phones.map(\.fingerprint), ["cc", "dd"])
    }

    func testCorruptTrustFileLoadsEmpty() throws {
        try "nonsense".write(to: tmpFile, atomically: true, encoding: .utf8)
        let s = TrustStore(fileURL: tmpFile)
        XCTAssertEqual(s.phones, [])
        XCTAssertFalse(s.isTrusted(Data([0xaa])))
    }
}
