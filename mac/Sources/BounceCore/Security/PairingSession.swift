import Foundation
import Security

/// One pairing window on the Mac: a fresh single-use secret for the QR path and the per-phone
/// confirmations for the code path. Thread-safe: the server queue asks `isOpen()` during TLS
/// handshakes while the main thread drives pairing.
///
/// The session ends when it expires or when one phone pairs (QR proof accepted, or both sides
/// confirmed the code).
public final class PairingSession {
    public enum Side: Hashable { case mac, phone }

    public let macFingerprint: Data
    /// 16 random bytes, carried in the QR code.
    public let secret: Data
    public let expiresAt: Date

    private let lock = NSLock()
    private var used = false
    private var confirmations: [Data: Set<Side>] = [:]

    public init(macFingerprint: Data, now: Date = Date(), duration: TimeInterval = 120) {
        self.macFingerprint = macFingerprint
        self.expiresAt = now.addingTimeInterval(duration)
        var bytes = Data(count: 16)
        let rc = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        precondition(rc == errSecSuccess, "SecRandomCopyBytes failed: \(rc)")
        self.secret = bytes
    }

    public func isOpen(at date: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return openLocked(at: date)
    }

    private func openLocked(at date: Date) -> Bool { !used && date < expiresAt }

    /// Code attempts per window that may end without success before the window closes. A MITM
    /// who learns Nm can compute the Mac's code and abort when it won't match the phone's; this
    /// bounds it to about 3 × 10⁻⁶ per window instead of letting it retry for 120 s.
    public static let maxFailedCodeAttempts = 3

    private var failedCodeAttemptCount = 0

    public var failedCodeAttempts: Int {
        lock.lock(); defer { lock.unlock() }
        return failedCodeAttemptCount
    }

    /// Counts one code attempt that got `pair_code` and then ended without success. Returns the
    /// new count; at `maxFailedCodeAttempts` the session is used up (no further pairing).
    @discardableResult
    public func recordFailedCodeAttempt() -> Int {
        lock.lock(); defer { lock.unlock() }
        failedCodeAttemptCount += 1
        if failedCodeAttemptCount >= Self.maxFailedCodeAttempts { used = true }
        return failedCodeAttemptCount
    }

    /// True only once, only while open, and only for a proof made with this session's secret over
    /// the Mac's and this phone's fingerprints. A wrong proof does not burn the secret.
    public func acceptQR(proof: Data, phoneFingerprint: Data, at date: Date = Date()) -> Bool {
        let expected = Pairing.proof(secret: secret, macFingerprint: macFingerprint, phoneFingerprint: phoneFingerprint)
        let matches = Self.constantTimeEqual(proof, expected)
        lock.lock(); defer { lock.unlock() }
        guard openLocked(at: date), matches else { return false }
        used = true
        return true
    }

    /// The 6-digit code both screens show for this phone.
    public func code(for phoneFingerprint: Data, phoneNonce: Data, macNonce: Data) -> String {
        Pairing.code(macFingerprint: macFingerprint, phoneFingerprint: phoneFingerprint,
                     phoneNonce: phoneNonce, macNonce: macNonce)
    }

    /// True if `nonce` is `Pairing.nonceLength` bytes and its SHA-256 equals `commit`, compared in
    /// constant time.
    public static func revealMatches(nonce: Data, commit: Data) -> Bool {
        let matches = constantTimeEqual(Pairing.commitment(nonce: nonce), commit)
        return matches && nonce.count == Pairing.nonceLength
    }

    /// Records one side's confirmation. Returns true (once) when both sides have confirmed this
    /// phone while the session is open; that ends the session.
    public func confirm(phoneFingerprint: Data, side: Side, at date: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard openLocked(at: date) else { return false }
        var sides = confirmations[phoneFingerprint, default: []]
        sides.insert(side)
        confirmations[phoneFingerprint] = sides
        guard sides.count == 2 else { return false }
        used = true
        confirmations.removeAll()
        return true
    }

    /// Forgets any confirmation for this phone (cancelled, rejected or disconnected).
    public func cancel(phoneFingerprint: Data) {
        lock.lock(); defer { lock.unlock() }
        confirmations[phoneFingerprint] = nil
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}
