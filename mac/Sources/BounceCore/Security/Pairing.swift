import Foundation
import CryptoKit
import Security

public enum Pairing {
    public static func fingerprint(certificateDER: Data) -> Data {
        Data(SHA256.hash(data: certificateDER))
    }

    /// Size in bytes of the code-pairing nonces `Np` (phone) and `Nm` (Mac).
    public static let nonceLength = 16

    /// 6-digit confirmation code: BE UInt32 of the first 4 bytes of
    /// SHA-256("bounce-pair-v2" || mac || phone || Np || Nm) mod 1e6, zero-padded.
    ///
    /// The phone commits to `Np` before it sees `Nm`, and `Nm` is sent only after both TLS
    /// identities are fixed, so a man in the middle cannot grind a certificate to match codes.
    public static func code(macFingerprint: Data, phoneFingerprint: Data, phoneNonce: Data, macNonce: Data) -> String {
        var input = Data("bounce-pair-v2".utf8)
        input.append(macFingerprint)
        input.append(phoneFingerprint)
        input.append(phoneNonce)
        input.append(macNonce)
        let d = Array(SHA256.hash(data: input))
        let n = (UInt32(d[0]) << 24) | (UInt32(d[1]) << 16) | (UInt32(d[2]) << 8) | UInt32(d[3])
        return String(format: "%06d", n % 1_000_000)
    }

    /// The phone's commitment to its nonce: SHA-256(Np).
    public static func commitment(nonce: Data) -> Data {
        Data(SHA256.hash(data: nonce))
    }

    /// `nonceLength` fresh random bytes from the system CSPRNG.
    public static func newNonce() -> Data {
        var bytes = Data(count: nonceLength)
        let rc = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, nonceLength, $0.baseAddress!) }
        precondition(rc == errSecSuccess, "SecRandomCopyBytes failed: \(rc)")
        return bytes
    }

    public static func proof(secret: Data, macFingerprint: Data, phoneFingerprint: Data) -> Data {
        var msg = macFingerprint
        msg.append(phoneFingerprint)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: secret))
        return Data(mac)
    }

    public static func hexPrefix(_ fp: Data) -> String { hex(fp.prefix(8)) }

    public static func hex(_ d: Data) -> String {
        d.map { String(format: "%02x", $0) }.joined()
    }

    public static func base64url(_ d: Data) -> String {
        d.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Strict base64url for the code-pairing `commit` and `nonce`: URL alphabet only, no padding,
    /// exactly the length that `byteCount` bytes encode to, and canonical (unused bits zero).
    public static func fromBase64urlStrict(_ s: String, byteCount: Int) -> Data? {
        let expectedLength = (byteCount * 4 + 2) / 3
        guard s.utf8.count == expectedLength,
              s.utf8.allSatisfy({ ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                                  || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D || $0 == 0x5F }),
              let d = fromBase64url(s), d.count == byteCount, base64url(d) == s else { return nil }
        return d
    }

    public static func fromBase64url(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b)
    }
}
