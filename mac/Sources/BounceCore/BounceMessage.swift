import Foundation

/// State of a phone call as reported by the Bounce Android app.
public enum CallState: String, Codable, Sendable {
    case ringing
    case answered
    case ended
    case missed
}

/// A single newline-delimited JSON message on the bridge protocol.
public struct BounceMessage: Codable, Sendable {
    public var v: Int?
    public var type: String
    public var state: CallState?
    public var number: String?
    public var name: String?
    public var device: String?
    public var android: String?
    public var transport: String?
    public var ts: Double?
    public var durationSec: Int?
    public var app: String?
    public var title: String?
    public var body: String?
    public var package: String?
    public var key: String?
    public var action: String?
    public var text: String?
    public var ok: Bool?
    public var message: String?
    public var canReply: Bool?
    public var icon: String?
    public var photo: String?
    /// Stable per-phone id sent in `hello` (Android's ANDROID_ID).
    public var deviceId: String?
    /// Battery percent 0–100, in `hello` and `battery` messages.
    public var battery: Int?
    public var charging: Bool?
    /// Pairing and file transfer fields (protocol v2).
    public var id: String?
    public var index: Int?
    public var size: Int64?
    public var mime: String?
    public var mode: String?
    public var proof: String?
    /// Code pairing: base64url SHA-256 of the phone's nonce, in `pair`.
    public var commit: String?
    /// Code pairing: base64url nonce, in `pair_code` (Mac's) and `pair_nonce` (phone's).
    public var nonce: String?
    public var files: [FileEntry]?

    public static let protocolVersion = 2

    public init(
        v: Int? = BounceMessage.protocolVersion,
        type: String,
        state: CallState? = nil,
        number: String? = nil,
        name: String? = nil,
        device: String? = nil,
        android: String? = nil,
        transport: String? = nil,
        ts: Double? = nil,
        durationSec: Int? = nil,
        app: String? = nil,
        title: String? = nil,
        body: String? = nil,
        package: String? = nil,
        key: String? = nil,
        action: String? = nil,
        text: String? = nil,
        ok: Bool? = nil,
        message: String? = nil,
        canReply: Bool? = nil,
        icon: String? = nil,
        photo: String? = nil,
        deviceId: String? = nil,
        battery: Int? = nil,
        charging: Bool? = nil,
        id: String? = nil,
        index: Int? = nil,
        size: Int64? = nil,
        mime: String? = nil,
        mode: String? = nil,
        proof: String? = nil,
        commit: String? = nil,
        nonce: String? = nil,
        files: [FileEntry]? = nil
    ) {
        self.v = v
        self.type = type
        self.state = state
        self.number = number
        self.name = name
        self.device = device
        self.android = android
        self.transport = transport
        self.ts = ts
        self.durationSec = durationSec
        self.app = app
        self.title = title
        self.body = body
        self.package = package
        self.key = key
        self.action = action
        self.text = text
        self.ok = ok
        self.message = message
        self.canReply = canReply
        self.icon = icon
        self.photo = photo
        self.deviceId = deviceId
        self.battery = battery
        self.charging = charging
        self.id = id
        self.index = index
        self.size = size
        self.mime = mime
        self.mode = mode
        self.proof = proof
        self.commit = commit
        self.nonce = nonce
        self.files = files
    }

    public func encodedLine() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data()
        return data + Data([0x0A])
    }
}

/// One file in a `file_offer`.
public struct FileEntry: Codable, Equatable, Sendable {
    public var index: Int
    public var name: String
    public var size: Int64
    public var mime: String?

    public init(index: Int, name: String, size: Int64, mime: String? = nil) {
        self.index = index
        self.name = name
        self.size = size
        self.mime = mime
    }
}

/// Splits a byte stream into newline-delimited JSON strings.
///
/// A line longer than `maxLineLength` bytes (terminated or not) sets `overflowed`. The framer then
/// discards its buffer and returns no further lines, so the caller should close the connection.
public struct LineFramer {
    private var buffer = Data()
    public let maxLineLength: Int
    public private(set) var overflowed = false

    public init(maxLineLength: Int = 1_000_000) {
        self.maxLineLength = maxLineLength
    }

    /// Returns the complete lines in `data`. Lines that precede an overflow are still returned.
    public mutating func append(_ data: Data) -> [String] {
        guard !overflowed else { return [] }
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            if buffer.distance(from: buffer.startIndex, to: newline) > maxLineLength {
                return overflow(lines)
            }
            let lineData = buffer[buffer.startIndex..<newline]
            var line = String(decoding: lineData, as: UTF8.self)
            if line.hasSuffix("\r") { line.removeLast() }
            if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.append(line)
            }
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        if buffer.count > maxLineLength { return overflow(lines) }
        return lines
    }

    private mutating func overflow(_ lines: [String]) -> [String] {
        overflowed = true
        buffer = Data()
        return lines
    }
}

public struct Peer: Sendable, Hashable {
    /// Unique per TCP connection, so two USB phones (both loopback) stay apart.
    public let id: UUID
    public let host: String
    /// SHA-256 of the phone's TLS client certificate (DER).
    public let fingerprint: Data

    public init(id: UUID = UUID(), host: String, fingerprint: Data) {
        self.id = id
        self.host = host
        self.fingerprint = fingerprint
    }

    /// adb reverse forwards the phone's localhost connection to the Mac's
    /// localhost, so a loopback peer means the USB transport is in use.
    public var transport: String {
        (host == "127.0.0.1" || host == "::1" || host == "localhost") ? "usb" : "wifi"
    }
}

public struct DeviceInfo: Sendable, Equatable {
    public var name: String
    public var android: String
    public var transport: String

    public init(name: String, android: String, transport: String) {
        self.name = name
        self.android = android
        self.transport = transport
    }
}

/// A phone known to this Mac. `id` is stable across reconnects.
public struct Phone: Identifiable, Sendable, Equatable {
    public let id: String
    public var name: String
    public var android: String
    public var transport: String
    public var isConnected: Bool
    public var connectedAt: Date
    /// Index into the UI's phone colour palette, fixed per phone.
    public var colorIndex: Int
    public var battery: Int?
    public var charging: Bool = false

    public init(id: String, name: String, android: String, transport: String,
                isConnected: Bool = true, connectedAt: Date = Date(), colorIndex: Int = 0) {
        self.id = id
        self.name = name
        self.android = android
        self.transport = transport
        self.isConnected = isConnected
        self.connectedAt = connectedAt
        self.colorIndex = colorIndex
    }

    public var info: DeviceInfo { DeviceInfo(name: name, android: android, transport: transport) }
}

public struct CallRecord: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var number: String
    public var name: String?
    public var state: CallState
    public var startedAt: Date
    public var endedAt: Date?
    public var duration: Int?
    public var device: String?
    /// Stable id of the phone the call came from (see `Phone.id`).
    public var phoneID: String?
    public var transport: String
    public var photo: Data?

    public init(
        id: UUID = UUID(),
        number: String,
        name: String? = nil,
        state: CallState,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        duration: Int? = nil,
        device: String? = nil,
        phoneID: String? = nil,
        transport: String,
        photo: Data? = nil
    ) {
        self.id = id
        self.number = number
        self.name = name
        self.state = state
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.duration = duration
        self.device = device
        self.phoneID = phoneID
        self.transport = transport
        self.photo = photo
    }

    public var displayNumber: String {
        PhoneNumber.pretty(number)
    }
}

public enum PhoneNumber {
    /// Formats common US-style numbers and otherwise returns the raw value.
    public static func pretty(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "Unknown number" }
        let digits = raw.filter(\.isNumber)
        if raw.hasPrefix("+") {
            if digits.count == 11, digits.hasPrefix("1") {
                let area = digits.dropFirst().prefix(3)
                let mid = digits.dropFirst(4).prefix(3)
                let last = digits.suffix(4)
                return "+1 (\(area)) \(mid)-\(last)"
            }
            return raw
        }
        if digits.count == 10 {
            let area = digits.prefix(3)
            let mid = digits.dropFirst(3).prefix(3)
            let last = digits.suffix(4)
            return "(\(area)) \(mid)-\(last)"
        }
        if digits.count == 11, digits.hasPrefix("1") {
            let area = digits.dropFirst().prefix(3)
            let mid = digits.dropFirst(4).prefix(3)
            let last = digits.suffix(4)
            return "+1 (\(area)) \(mid)-\(last)"
        }
        return raw
    }

    public static func durationText(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        let rest = seconds % 60
        if minutes < 60 { return rest == 0 ? "\(minutes)m" : "\(minutes)m \(rest)s" }
        let hours = minutes / 60
        return "\(hours)h \(minutes % 60)m"
    }
}
