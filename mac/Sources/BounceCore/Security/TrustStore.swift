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
///
/// Mutations take an exclusive `flock` on `<file>.lock`, reload the file inside it, change the
/// list and write it back, so two processes (menu app and CLI) never overwrite each other. A file
/// that exists but does not decode is renamed to `<file>.corrupt` before it is overwritten.
public final class TrustStore {
    public static var defaultURL: URL {
        DeviceIdentity.supportDirectory.appendingPathComponent("trusted-phones.json")
    }

    public let fileURL: URL
    private var lockURL: URL { fileURL.appendingPathExtension("lock") }
    private var corruptURL: URL { fileURL.appendingPathExtension("corrupt") }
    private let lock = NSLock()
    private var _phones: [TrustedPhone] = []

    public var phones: [TrustedPhone] {
        lock.lock(); defer { lock.unlock() }
        return _phones
    }

    public init(fileURL: URL = TrustStore.defaultURL) {
        self.fileURL = fileURL
        reload()
    }

    public func isTrusted(_ fp: Data) -> Bool {
        entry(for: fp) != nil
    }

    /// The trust entry for a certificate fingerprint, if any.
    public func entry(for fp: Data) -> TrustedPhone? {
        let hex = Pairing.hex(fp)
        return phones.first { $0.fingerprint.lowercased() == hex }
    }

    /// Adds `p`, replacing any entry with the same fingerprint or the same (non-nil) deviceId.
    /// Returns the replaced entry, if any.
    @discardableResult
    public func add(_ p: TrustedPhone) -> TrustedPhone? {
        var p = p
        p.fingerprint = p.fingerprint.lowercased()
        return mutate { list -> TrustedPhone? in
            let matches = { (q: TrustedPhone) -> Bool in
                q.fingerprint.lowercased() == p.fingerprint || (p.deviceId != nil && q.deviceId == p.deviceId)
            }
            let index = list.firstIndex(where: matches)
            let replaced = index.map { list[$0] }
            if let index {
                list[index] = p
                var i = list.count - 1
                while i > index { if matches(list[i]) { list.remove(at: i) }; i -= 1 }
            } else {
                list.append(p)
            }
            return replaced
        }
    }

    public func remove(fingerprint: String) {
        let fp = fingerprint.lowercased()
        mutate { list in list.removeAll { $0.fingerprint.lowercased() == fp } }
    }

    /// Re-reads the file. Missing or undecodable → empty (the file itself is left alone here;
    /// a corrupt file is only moved aside by a mutation, under the file lock).
    public func reload() {
        let list: [TrustedPhone]
        switch Self.read(fileURL) {
        case .missing, .corrupt: list = []
        case .ok(let l): list = l
        }
        lock.lock(); _phones = list; lock.unlock()
    }

    // MARK: - Private

    private enum ReadResult { case missing, corrupt, ok([TrustedPhone]) }

    private static func read(_ url: URL) -> ReadResult {
        guard let data = try? Data(contentsOf: url) else { return .missing }
        guard let list = try? decoder.decode([TrustedPhone].self, from: data) else { return .corrupt }
        return .ok(list)
    }

    /// Reload, change and save under both the cross-process file lock and the in-process lock.
    /// If the file lock cannot be taken (directory not creatable), the change applies in memory only.
    @discardableResult
    private func mutate<T>(_ body: (inout [TrustedPhone]) -> T) -> T {
        var result: T?
        do {
            try SecureFile.ensureDirectory(fileURL.deletingLastPathComponent())
            try SecureFile.withExclusiveLock(lockURL) {
                lock.lock(); defer { lock.unlock() }
                switch Self.read(fileURL) {
                case .missing:
                    _phones = []
                case .corrupt:
                    NSLog("Bounce: %@ is corrupt; moving it to %@", fileURL.path, corruptURL.lastPathComponent)
                    _ = Darwin.rename(fileURL.path, corruptURL.path)
                    _phones = []
                case .ok(let list):
                    _phones = list
                }
                result = body(&_phones)
                // Saved while both locks are held, so the file always matches the newest list.
                try SecureFile.write(try Self.encoder.encode(_phones), to: fileURL)
            }
        } catch {
            NSLog("Bounce: could not save trusted phones: \(error)")
        }
        if let result { return result }
        lock.lock(); defer { lock.unlock() }
        return body(&_phones)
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
