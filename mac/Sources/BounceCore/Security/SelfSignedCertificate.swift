import Foundation
import CryptoKit

/// Builds a self-signed X.509 v3 certificate (ecdsa-with-SHA256, P-256) as DER, by hand.
/// Subject = issuer = `CN=<commonName>`, valid from now - 1 day to now + 20 years.
public enum SelfSignedCertificate {
    public enum Error: Swift.Error { case badDate }

    public static func make(key: P256.Signing.PrivateKey, commonName: String, serial: Data) throws -> Data {
        let now = Date()
        let cal = Calendar(identifier: .gregorian)
        guard let notBefore = cal.date(byAdding: .day, value: -1, to: now),
              let notAfter = cal.date(byAdding: .year, value: 20, to: now) else { throw Error.badDate }

        let ecdsaWithSHA256 = DER.sequence([DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])])
        let name = DER.sequence([DER.set([DER.sequence([
            DER.oid([0x55, 0x04, 0x03]),                       // 2.5.4.3 commonName
            DER.tlv(0x0c, Data(commonName.utf8)),              // UTF8String
        ])])])
        let spki = DER.sequence([
            DER.sequence([
                DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]),        // id-ecPublicKey
                DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]),  // prime256v1
            ]),
            DER.bitString(key.publicKey.x963Representation),
        ])
        let extensions = DER.tlv(0xa3, DER.sequence([
            // basicConstraints (critical): CA:FALSE (empty SEQUENCE)
            DER.sequence([DER.oid([0x55, 0x1d, 0x13]), DER.boolean(true), DER.octetString(DER.sequence([]))]),
            // keyUsage (critical): digitalSignature
            DER.sequence([DER.oid([0x55, 0x1d, 0x0f]), DER.boolean(true), DER.octetString(DER.tlv(0x03, Data([0x07, 0x80])))]),
            // extKeyUsage: serverAuth, clientAuth
            DER.sequence([DER.oid([0x55, 0x1d, 0x25]), DER.octetString(DER.sequence([
                DER.oid([0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01]),
                DER.oid([0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02]),
            ]))]),
        ]))

        let tbs = DER.sequence([
            DER.tlv(0xa0, DER.integer(Data([2]))),             // [0] version v3
            DER.integer(serial),
            ecdsaWithSHA256,
            name,                                              // issuer
            DER.sequence([DER.time(notBefore), DER.time(notAfter)]),
            name,                                              // subject
            spki,
            extensions,
        ])
        let signature = try key.signature(for: tbs).derRepresentation
        return DER.sequence([tbs, ecdsaWithSHA256, DER.bitString(signature)])
    }
}

/// Minimal DER encoder: just what the certificate above needs.
enum DER {
    static func tlv(_ tag: UInt8, _ value: Data) -> Data {
        var out = Data([tag])
        let n = value.count
        if n < 0x80 {
            out.append(UInt8(n))
        } else {
            var len = [UInt8]()
            var m = n
            while m > 0 { len.insert(UInt8(m & 0xff), at: 0); m >>= 8 }
            out.append(0x80 | UInt8(len.count))
            out.append(contentsOf: len)
        }
        out.append(value)
        return out
    }

    static func sequence(_ items: [Data]) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ items: [Data]) -> Data { tlv(0x31, items.reduce(Data(), +)) }
    static func oid(_ encoded: [UInt8]) -> Data { tlv(0x06, Data(encoded)) }
    static func boolean(_ b: Bool) -> Data { tlv(0x01, Data([b ? 0xff : 0x00])) }
    static func octetString(_ d: Data) -> Data { tlv(0x04, d) }
    static func bitString(_ d: Data) -> Data { tlv(0x03, Data([0x00]) + d) }

    /// Non-negative INTEGER from big-endian magnitude bytes.
    static func integer(_ magnitude: Data) -> Data {
        var bytes = Array(magnitude.drop(while: { $0 == 0 }))
        if bytes.isEmpty || bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(0x02, Data(bytes))
    }

    /// UTCTime before 2050, GeneralizedTime from 2050 (RFC 5280 4.1.2.5).
    static func time(_ date: Date) -> Data {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy"
        let year = Int(f.string(from: date)) ?? 0
        if year < 2050 {
            f.dateFormat = "yyMMddHHmmss'Z'"
            return tlv(0x17, Data(f.string(from: date).utf8))
        }
        f.dateFormat = "yyyyMMddHHmmss'Z'"
        return tlv(0x18, Data(f.string(from: date).utf8))
    }
}
