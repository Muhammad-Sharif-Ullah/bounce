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

    /// Two stores on one file (menu app and CLI): a mutation reloads from disk under the file lock,
    /// so neither overwrites the other's entries.
    func testMutationsMergeAcrossInstances() {
        let a = TrustStore(fileURL: tmpFile)
        let b = TrustStore(fileURL: tmpFile)          // loaded before a writes
        a.add(.init(fingerprint: "aa", name: "A", deviceId: "d1", pairedAt: .now))
        b.add(.init(fingerprint: "bb", name: "B", deviceId: "d2", pairedAt: .now))
        XCTAssertEqual(b.phones.map(\.fingerprint), ["aa", "bb"])
        XCTAssertEqual(TrustStore(fileURL: tmpFile).phones.map(\.fingerprint), ["aa", "bb"])
        a.remove(fingerprint: "bb")
        XCTAssertEqual(TrustStore(fileURL: tmpFile).phones.map(\.fingerprint), ["aa"])
    }

    func testConcurrentAddsFromSeparateStoresAllPersist() {
        let stores = [TrustStore(fileURL: tmpFile), TrustStore(fileURL: tmpFile)]
        let group = DispatchGroup()
        for (i, store) in stores.enumerated() {
            group.enter()
            Thread {
                for n in 0..<20 {
                    store.add(.init(fingerprint: String(format: "%02x%02x", i, n), name: "P", deviceId: nil, pairedAt: .now))
                }
                group.leave()
            }.start()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 20), .success)
        XCTAssertEqual(TrustStore(fileURL: tmpFile).phones.count, 40)
    }

    func testCorruptTrustFileKeptAsideBeforeOverwrite() throws {
        try "nonsense".write(to: tmpFile, atomically: true, encoding: .utf8)
        let s = TrustStore(fileURL: tmpFile)
        s.add(.init(fingerprint: "aa", name: "A", deviceId: nil, pairedAt: .now))
        let aside = root.appendingPathComponent("trusted-phones.json.corrupt")
        XCTAssertEqual(try String(contentsOf: aside, encoding: .utf8), "nonsense")
        XCTAssertEqual(TrustStore(fileURL: tmpFile).phones.map(\.fingerprint), ["aa"])
    }
}
