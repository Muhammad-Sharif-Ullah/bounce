// The Mac's TLS identity: a P-256 key and a self-signed certificate, plus the `SecIdentity`
// that Network.framework needs to present them.
//
// The `SecIdentity` method (a private file keychain in the identity directory, unlocked with a
// random password kept in a 0600 file, holding the key imported as SEC1 with an
// "any application" ACL) is the one from docs/superpowers/notes/2026-12-04-mac-tls-identity-spike.md.
// It was verified on macOS 26 only. Because of the any-app ACL and the password file, any process
// running as the same user can read the files and use the key: the protection is the 0600 files
// inside a 0700 directory, the same trust level as a key in a 0600 file. The login keychain and the
// keychain search list are never touched.
//
// The SecKeychain / SecAccess / SecACL APIs used below are deprecated (10.10) but still work; they
// are kept in this file only.

import Foundation
import CryptoKit
import Security

public final class DeviceIdentity {
    public enum IdentityError: Error, CustomStringConvertible {
        case keychain(String, OSStatus)
        case badCertificate
        case signProbeTimedOut
        case signProbeFailed(String)
        case keyMismatch

        public var description: String {
            switch self {
            case let .keychain(op, status):
                let msg = SecCopyErrorMessageString(status, nil) as String? ?? ""
                return "\(op) failed: \(status) \(msg)"
            case .badCertificate: return "stored certificate could not be parsed"
            case .signProbeTimedOut: return "signing with the identity key timed out (keychain prompt?)"
            case let .signProbeFailed(why): return "signing with the identity key failed: \(why)"
            case .keyMismatch: return "key.raw does not match the loaded certificate"
            }
        }
    }

    /// `~/Library/Application Support/Bounce`
    public static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Bounce", isDirectory: true)
    }

    /// `~/Library/Application Support/Bounce/identity`
    public static var defaultDirectory: URL {
        supportDirectory.appendingPathComponent("identity", isDirectory: true)
    }

    public let directory: URL
    public let certificateDER: Data
    /// SHA-256 of `certificateDER`.
    public let fingerprint: Data

    private let cacheLock = NSLock()
    private var cachedIdentity: SecIdentity?

    private init(directory: URL, certificateDER: Data) {
        self.directory = directory
        self.certificateDER = certificateDER
        self.fingerprint = Pairing.fingerprint(certificateDER: certificateDER)
    }

    // MARK: - Files

    private static let keyName = "key.raw"
    private static let certName = "cert.der"
    private static let lockName = ".lock"
    private static let keychainName = "bounce.keychain-db"
    private static let passwordName = "keychain-password"

    /// Loads the identity from `directory`, creating a new key and certificate if either file is
    /// missing or unusable. Serialised across threads and processes with `flock` on `.lock`.
    public static func loadOrCreate(directory: URL = DeviceIdentity.defaultDirectory,
                                    commonName: String) throws -> DeviceIdentity {
        try SecureFile.ensureDirectory(directory)
        return try SecureFile.withExclusiveLock(directory.appendingPathComponent(lockName)) {
            let keyURL = directory.appendingPathComponent(keyName)
            let certURL = directory.appendingPathComponent(certName)
            if let der = loadExisting(keyURL: keyURL, certURL: certURL) {
                // Repair permissions in case something loosened them.
                _ = chmod(keyURL.path, 0o600)
                _ = chmod(certURL.path, 0o600)
                return DeviceIdentity(directory: directory, certificateDER: der)
            }
            let fm = FileManager.default
            if fm.fileExists(atPath: keyURL.path) || fm.fileExists(atPath: certURL.path) {
                NSLog("Bounce: identity files in %@ failed validation; generating a new identity "
                      + "(paired phones will need to pair again)", directory.path)
            }
            // New identity: any keychain built for an old key is stale.
            removeKeychain(in: directory)
            let key = P256.Signing.PrivateKey()
            var serial = Data(count: 16)
            let rc = serial.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
            guard rc == errSecSuccess else { throw IdentityError.keychain("SecRandomCopyBytes", rc) }
            serial[0] &= 0x7f
            let der = try SelfSignedCertificate.make(key: key, commonName: commonName, serial: serial)
            try SecureFile.write(key.rawRepresentation, to: keyURL)
            try SecureFile.write(der, to: certURL)
            return DeviceIdentity(directory: directory, certificateDER: der)
        }
    }

    /// Returns the certificate DER if the key and certificate exist, parse, and belong together.
    private static func loadExisting(keyURL: URL, certURL: URL) -> Data? {
        guard let raw = try? Data(contentsOf: keyURL),
              let key = try? P256.Signing.PrivateKey(rawRepresentation: raw),
              let der = try? Data(contentsOf: certURL),
              let cert = SecCertificateCreateWithData(nil, der as CFData),
              let pub = SecCertificateCopyKey(cert),
              let pubData = SecKeyCopyExternalRepresentation(pub, nil) as Data?,
              pubData == key.publicKey.x963Representation else { return nil }
        return der
    }

    private func loadKey() throws -> P256.Signing.PrivateKey {
        let raw = try Data(contentsOf: directory.appendingPathComponent(Self.keyName))
        return try P256.Signing.PrivateKey(rawRepresentation: raw)
    }

    // MARK: - SecIdentity

    /// The identity for `NWProtocolTLS` (`sec_identity_create`). Builds the private keychain on
    /// first use, opens it afterwards. Keychain UI is disabled for the duration, and a signature
    /// probe with a timeout makes a would-be prompt an error instead of a hang.
    public func secIdentity() throws -> SecIdentity {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cachedIdentity { return cachedIdentity }

        let identity = try SecureFile.withExclusiveLock(directory.appendingPathComponent(Self.lockName)) {
            try Self.withoutKeychainUI { try self.openOrCreateKeychainIdentity() }
        }
        try Self.withoutKeychainUI { try Self.signProbe(identity) }
        cachedIdentity = identity
        return identity
    }

    private func openOrCreateKeychainIdentity() throws -> SecIdentity {
        guard let cert = SecCertificateCreateWithData(nil, certificateDER as CFData) else {
            throw IdentityError.badCertificate
        }
        let kcURL = directory.appendingPathComponent(Self.keychainName)
        let pwURL = directory.appendingPathComponent(Self.passwordName)
        let fm = FileManager.default

        if fm.fileExists(atPath: kcURL.path), let pw = try? Data(contentsOf: pwURL), !pw.isEmpty {
            do {
                let kc = try Self.openKeychain(path: kcURL.path, password: pw)
                return try Self.identity(in: kc, cert: cert)
            } catch {
                NSLog("Bounce: identity keychain unusable (\(error)); rebuilding it")
            }
        }
        // Missing password, missing keychain, or an unusable one: rebuild both, but only from a key
        // that belongs to this certificate (key.raw may have been replaced since we loaded).
        let key = try loadKey()
        guard let pub = SecCertificateCopyKey(cert),
              let pubData = SecKeyCopyExternalRepresentation(pub, nil) as Data?,
              pubData == key.publicKey.x963Representation else {
            NSLog("Bounce: key.raw in %@ does not match the loaded certificate; not rebuilding the keychain",
                  directory.path)
            throw IdentityError.keyMismatch
        }
        Self.removeKeychain(in: directory)
        return try createKeychainIdentity(kcPath: kcURL.path, pwURL: pwURL, cert: cert, key: key)
    }

    private func createKeychainIdentity(kcPath: String, pwURL: URL, cert: SecCertificate,
                                        key: P256.Signing.PrivateKey) throws -> SecIdentity {
        var pw = Data(count: 32)
        let rc = pw.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard rc == errSecSuccess else { throw IdentityError.keychain("SecRandomCopyBytes", rc) }
        try SecureFile.write(pw, to: pwURL)

        // 1. Create (absolute path, no prompt, default initial access).
        var kcOut: SecKeychain?
        var status = pw.withUnsafeBytes {
            SecKeychainCreate(kcPath, UInt32($0.count), $0.baseAddress, false, nil, &kcOut)
        }
        guard status == errSecSuccess, let kc = kcOut else { throw IdentityError.keychain("SecKeychainCreate", status) }
        // securityd creates the file 0644 (umask); tighten it.
        _ = chmod(kcPath, 0o600)

        // 2. Never auto-lock.
        var settings = SecKeychainSettings(version: UInt32(SEC_KEYCHAIN_SETTINGS_VERS1), lockOnSleep: false,
                                           useLockInterval: false, lockInterval: UInt32(INT32_MAX))
        status = SecKeychainSetSettings(kc, &settings)
        guard status == errSecSuccess else { throw IdentityError.keychain("SecKeychainSetSettings", status) }

        // 3. Any-application access (owner/ChangeACL entry left alone).
        let access = try Self.anyApplicationAccess()

        // 4. Import the key as SEC1 DER.
        let sec1 = Self.sec1DER(key)
        var format = SecExternalFormat.formatOpenSSL
        var itemType = SecExternalItemType.itemTypePrivateKey
        var params = SecItemImportExportKeyParameters()
        params.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
        params.accessRef = Unmanaged.passUnretained(access)
        var items: CFArray?
        status = withExtendedLifetime(access) {
            SecItemImport(sec1 as CFData, nil, &format, &itemType, [], &params, kc, &items)
        }
        guard status == errSecSuccess else { throw IdentityError.keychain("SecItemImport", status) }

        // 5. Add the certificate.
        status = SecItemAdd([
            kSecClass: kSecClassCertificate,
            kSecValueRef: cert,
            kSecUseKeychain: kc,
            kSecAttrLabel: "Bounce TLS cert",
        ] as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw IdentityError.keychain("SecItemAdd(certificate)", status)
        }
        return try Self.identity(in: kc, cert: cert)
    }

    private static func openKeychain(path: String, password: Data) throws -> SecKeychain {
        var kcOut: SecKeychain?
        var status = SecKeychainOpen(path, &kcOut)
        guard status == errSecSuccess, let kc = kcOut else { throw IdentityError.keychain("SecKeychainOpen", status) }
        status = password.withUnsafeBytes { SecKeychainUnlock(kc, UInt32($0.count), $0.baseAddress, true) }
        guard status == errSecSuccess else { throw IdentityError.keychain("SecKeychainUnlock", status) }
        return kc
    }

    private static func identity(in kc: SecKeychain, cert: SecCertificate) throws -> SecIdentity {
        var out: SecIdentity?
        let status = SecIdentityCreateWithCertificate(kc, cert, &out)
        guard status == errSecSuccess, let identity = out else {
            throw IdentityError.keychain("SecIdentityCreateWithCertificate", status)
        }
        return identity
    }

    private static func anyApplicationAccess() throws -> SecAccess {
        var accessOut: SecAccess?
        var status = SecAccessCreate("Bounce TLS key" as CFString, nil, &accessOut)
        guard status == errSecSuccess, let access = accessOut else { throw IdentityError.keychain("SecAccessCreate", status) }
        var aclsOut: CFArray?
        status = SecAccessCopyACLList(access, &aclsOut)
        guard status == errSecSuccess, let acls = aclsOut as? [SecACL] else {
            throw IdentityError.keychain("SecAccessCopyACLList", status)
        }
        for acl in acls {
            let auths = SecACLCopyAuthorizations(acl) as? [String] ?? []
            if auths.contains(kSecACLAuthorizationChangeACL as String) { continue }
            var apps: CFArray?
            var desc: CFString?
            var prompt = SecKeychainPromptSelector()
            status = SecACLCopyContents(acl, &apps, &desc, &prompt)
            guard status == errSecSuccess else { throw IdentityError.keychain("SecACLCopyContents", status) }
            status = SecACLSetContents(acl, nil, desc ?? ("Bounce TLS key" as CFString), [])
            guard status == errSecSuccess else { throw IdentityError.keychain("SecACLSetContents", status) }
        }
        return access
    }

    /// SEC1 ECPrivateKey DER for P-256 from CryptoKit's x963 form (04 || X || Y || D).
    static func sec1DER(_ key: P256.Signing.PrivateKey) -> Data {
        let x963 = key.x963Representation           // 97 bytes
        var der = Data([0x30, 0x77, 0x02, 0x01, 0x01, 0x04, 0x20])
        der.append(x963.suffix(32))                 // D
        der.append(contentsOf: [0xa0, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07])
        der.append(contentsOf: [0xa1, 0x44, 0x03, 0x42, 0x00])
        der.append(x963.prefix(65))                 // 04 || X || Y
        return der
    }

    /// Deletes the private keychain and its password (never any other keychain).
    private static func removeKeychain(in directory: URL) {
        let kcPath = directory.appendingPathComponent(keychainName).path
        if FileManager.default.fileExists(atPath: kcPath) {
            var kc: SecKeychain?
            if SecKeychainOpen(kcPath, &kc) == errSecSuccess, let kc { _ = SecKeychainDelete(kc) }
            try? FileManager.default.removeItem(atPath: kcPath)
        }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(passwordName))
    }

    /// Runs `body` with keychain user interaction disabled, so operations that would prompt
    /// fail with errSecInteractionNotAllowed instead. Process-wide; restored afterwards.
    private static let uiLock = NSLock()
    private static func withoutKeychainUI<T>(_ body: () throws -> T) throws -> T {
        uiLock.lock()
        defer { uiLock.unlock() }
        var previous: DarwinBoolean = true
        _ = SecKeychainGetUserInteractionAllowed(&previous)
        _ = SecKeychainSetUserInteractionAllowed(false)
        defer { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return try body()
    }

    /// Signs a test message with the identity's key. A missing any-app ACL shows up here as a
    /// prompt; with UI disabled and a timeout it becomes an error instead.
    private static func signProbe(_ identity: SecIdentity, timeout: TimeInterval = 10) throws {
        var keyOut: SecKey?
        let status = SecIdentityCopyPrivateKey(identity, &keyOut)
        guard status == errSecSuccess, let key = keyOut else {
            throw IdentityError.keychain("SecIdentityCopyPrivateKey", status)
        }
        let done = DispatchSemaphore(value: 0)
        let box = ProbeResult()
        DispatchQueue.global(qos: .userInitiated).async {
            var err: Unmanaged<CFError>?
            let sig = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256,
                                            Data("bounce-probe".utf8) as CFData, &err)
            box.set(sig == nil ? (err?.takeRetainedValue().localizedDescription ?? "unknown error") : nil)
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { throw IdentityError.signProbeTimedOut }
        if let failure = box.get() { throw IdentityError.signProbeFailed(failure) }
    }

    private final class ProbeResult: @unchecked Sendable {
        private let lock = NSLock()
        private var failure: String?
        func set(_ f: String?) { lock.lock(); failure = f; lock.unlock() }
        func get() -> String? { lock.lock(); defer { lock.unlock() }; return failure }
    }
}
