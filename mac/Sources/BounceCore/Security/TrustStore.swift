import Foundation

public struct TrustedPhone: Codable, Equatable {
    /// SHA-256 of the phone's certificate DER, lowercase hex.
    public var fingerprint: String
    public var name: String
    public var deviceId: String?
    public var pairedAt: Date

    public init(fingerprint: String, name: String, deviceId: String?, pairedAt: Date) {
        self.fingerprint = fingerprint
        self.name = name
        self.deviceId = deviceId
        self.pairedAt = pairedAt
    }
}

/// Paired phones, persisted as JSON in a 0600 file (shared by the menu app and the CLI).
/// A missing or unreadable file loads as an empty list.
public final class TrustStore {
    public static var defaultURL: URL {
        DeviceIdentity.supportDirectory.appendingPathComponent("trusted-phones.json")
    }

    public let fileURL: URL
    private let lock = NSLock()
    private var _phones: [TrustedPhone] = []

    public private(set) var phones: [TrustedPhone] {
        get { lock.lock(); defer { lock.unlock() }; return _phones }
        set { lock.lock(); _phones = newValue; lock.unlock() }
    }

    public init(fileURL: URL = TrustStore.defaultURL) {
        self.fileURL = fileURL
        reload()
    }

    public func isTrusted(_ fp: Data) -> Bool {
        let hex = Pairing.hex(fp)
        return phones.contains { $0.fingerprint.lowercased() == hex }
    }

    /// Adds `p`, replacing any entry with the same fingerprint or the same (non-nil) deviceId.
    /// Returns the replaced entry, if any.
    @discardableResult
    public func add(_ p: TrustedPhone) -> TrustedPhone? {
        var p = p
        p.fingerprint = p.fingerprint.lowercased()
        lock.lock()
        let matches = { (q: TrustedPhone) -> Bool in
            q.fingerprint.lowercased() == p.fingerprint || (p.deviceId != nil && q.deviceId == p.deviceId)
        }
        let index = _phones.firstIndex(where: matches)
        let replaced = index.map { _phones[$0] }
        if let index {
            _phones[index] = p
            var i = _phones.count - 1
            while i > index { if matches(_phones[i]) { _phones.remove(at: i) }; i -= 1 }
        } else {
            _phones.append(p)
        }
        let snapshot = _phones
        lock.unlock()
        save(snapshot)
        return replaced
    }

    public func remove(fingerprint: String) {
        let fp = fingerprint.lowercased()
        lock.lock()
        _phones.removeAll { $0.fingerprint.lowercased() == fp }
        let snapshot = _phones
        lock.unlock()
        save(snapshot)
    }

    public func reload() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? Self.decoder.decode([TrustedPhone].self, from: data) else {
            phones = []
            return
        }
        phones = list
    }

    private func save(_ list: [TrustedPhone]) {
        do {
            try SecureFile.ensureDirectory(fileURL.deletingLastPathComponent())
            try SecureFile.write(try Self.encoder.encode(list), to: fileURL)
        } catch {
            NSLog("Bounce: could not save trusted phones: \(error)")
        }
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
