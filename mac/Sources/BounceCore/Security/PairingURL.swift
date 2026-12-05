import Foundation

public struct PairingURL {
    public var name: String
    public var hosts: [String]
    public var port: UInt16
    public var fingerprint: Data
    public var secret: Data

    public init(name: String, hosts: [String], port: UInt16, fingerprint: Data, secret: Data) {
        self.name = name
        self.hosts = hosts
        self.port = port
        self.fingerprint = fingerprint
        self.secret = secret
    }

    /// The most hosts a QR code carries; the phone ignores any beyond this.
    public static let maxHosts = 8

    /// The hosts worth putting in a QR code: private IPv4 literals only (10/8, 172.16/12,
    /// 192.168/16), de-duplicated, in the given order, at most `maxHosts`. The phone drops
    /// anything else, so VPN (e.g. Tailscale 100.64/10), public and loopback addresses are left out.
    public static func qrHosts(_ addresses: [String]) -> [String] {
        var result: [String] = []
        for address in addresses where isPrivateIPv4(address) && !result.contains(address) {
            result.append(address)
            if result.count == maxHosts { break }
        }
        return result
    }

    static func isPrivateIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 3, p.allSatisfy({ $0.isASCII && $0.isNumber }),
                  p.count == 1 || p.first != "0", let n = Int(p), n <= 255 else { return false }
            octets.append(n)
        }
        return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
    }

    public var string: String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        let n = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return "bounce://pair?v=2&n=\(n)&h=\(hosts.joined(separator: ","))&p=\(port)"
            + "&fp=\(Pairing.base64url(fingerprint))&s=\(Pairing.base64url(secret))"
    }
}
