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

    public var string: String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        let n = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return "bounce://pair?v=2&n=\(n)&h=\(hosts.joined(separator: ","))&p=\(port)"
            + "&fp=\(Pairing.base64url(fingerprint))&s=\(Pairing.base64url(secret))"
    }
}
