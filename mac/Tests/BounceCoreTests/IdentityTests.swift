import XCTest
import CryptoKit
import Security
@testable import BounceCore

final class IdentityTests: XCTestCase {
    var root: URL!
    var tmp: URL!

    override func setUpWithError() throws {
        root = try makeTempDir()
        tmp = root.appendingPathComponent("identity", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testCertificateParsesAndVerifies() throws {
        let key = P256.Signing.PrivateKey()
        let der = try SelfSignedCertificate.make(key: key, commonName: "Bounce Test", serial: Data([1,2,3]))
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        XCTAssertEqual(SecCertificateCopySubjectSummary(cert) as String?, "Bounce Test")
        let pub = try XCTUnwrap(SecCertificateCopyKey(cert))
        XCTAssertEqual(SecKeyCopyExternalRepresentation(pub, nil) as Data?, key.publicKey.x963Representation)
    }

    func testCertificateSelfSignatureVerifies() throws {
        let key = P256.Signing.PrivateKey()
        // High bit set in the serial exercises the INTEGER sign-padding path.
        let der = try SelfSignedCertificate.make(key: key, commonName: "Bounce Test", serial: Data([0x80, 1]))
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
        let t = try XCTUnwrap(trust)
        SecTrustSetAnchorCertificates(t, [cert] as CFArray)
        SecTrustSetAnchorCertificatesOnly(t, true)
        var err: CFError?
        XCTAssertTrue(SecTrustEvaluateWithError(t, &err), "\(String(describing: err))")
    }

    func testIdentityPersistsAndIsPrivate() throws {
        let a = try DeviceIdentity.loadOrCreate(directory: tmp, commonName: "X")
        let b = try DeviceIdentity.loadOrCreate(directory: tmp, commonName: "X")
        XCTAssertEqual(a.fingerprint, b.fingerprint)
        XCTAssertEqual(a.fingerprint, Pairing.fingerprint(certificateDER: a.certificateDER))
        XCTAssertEqual(try posixPermissions(tmp), 0o700)
        for f in try FileManager.default.contentsOfDirectory(atPath: tmp.path) {
            XCTAssertEqual(try posixPermissions(tmp.appendingPathComponent(f)), 0o600, f)
        }
        _ = try a.secIdentity()
    }

    func testSecIdentitySignsAndReopens() throws {
        let a = try DeviceIdentity.loadOrCreate(directory: tmp, commonName: "X")
        let id1 = try a.secIdentity()
        // A fresh instance re-opens the existing keychain rather than creating it.
        let b = try DeviceIdentity.loadOrCreate(directory: tmp, commonName: "X")
        let id2 = try b.secIdentity()
        for id in [id1, id2] {
            var cert: SecCertificate?
            XCTAssertEqual(SecIdentityCopyCertificate(id, &cert), errSecSuccess)
            XCTAssertEqual(SecCertificateCopyData(try XCTUnwrap(cert)) as Data, a.certificateDER)
        }
        XCTAssertEqual(try posixPermissions(tmp.appendingPathComponent("bounce.keychain-db")), 0o600)
        XCTAssertEqual(try posixPermissions(tmp.appendingPathComponent("keychain-password")), 0o600)
    }

    func testConcurrentLoadOrCreateAgrees() throws {
        let group = DispatchGroup()
        var results = [Data?](repeating: nil, count: 8)
        let lock = NSLock()
        let dir = tmp!
        for i in 0..<8 {
            group.enter()
            Thread {
                let fp = try? DeviceIdentity.loadOrCreate(directory: dir, commonName: "X").fingerprint
                lock.lock(); results[i] = fp; lock.unlock()
                group.leave()
            }.start()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        XCTAssertNotNil(results[0])
        XCTAssertEqual(Set(results.compactMap { $0 }).count, 1)
        XCTAssertFalse(results.contains(nil))
    }

    /// The keychain rebuild path must not build an identity from a key that does not match the
    /// certificate; it throws and leaves the existing keychain alone.
    func testKeychainRebuildRefusesMismatchedKey() throws {
        let a = try DeviceIdentity.loadOrCreate(directory: tmp, commonName: "X")
        _ = try a.secIdentity()
        let kc = tmp.appendingPathComponent("bounce.keychain-db")
        XCTAssertTrue(FileManager.default.fileExists(atPath: kc.path))
        let b = try DeviceIdentity.loadOrCreate(directory: tmp, commonName: "X")
        // Force the rebuild path (no password) and swap the key underneath the loaded identity.
        try FileManager.default.removeItem(at: tmp.appendingPathComponent("keychain-password"))
        try SecureFile.write(P256.Signing.PrivateKey().rawRepresentation, to: tmp.appendingPathComponent("key.raw"))
        XCTAssertThrowsError(try b.secIdentity()) { error in
            guard case DeviceIdentity.IdentityError.keyMismatch = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: kc.path), "keychain must not be removed")
    }

    func testCorruptIdentityIsRegenerated() throws {
        let a = try DeviceIdentity.loadOrCreate(directory: tmp, commonName: "X")
        try SecureFile.write(Data("junk".utf8), to: tmp.appendingPathComponent("cert.der"))
        let b = try DeviceIdentity.loadOrCreate(directory: tmp, commonName: "X")
        XCTAssertNotEqual(a.fingerprint, b.fingerprint)
    }
}
