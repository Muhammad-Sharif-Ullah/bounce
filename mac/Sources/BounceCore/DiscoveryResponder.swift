import Foundation
import Network

/// Answers UDP discovery probes from the Android app so Wi-Fi pairing needs
/// no manual IP entry.
public final class DiscoveryResponder {
    public static let discoveryPort: UInt16 = 8766
    private let tcpPort: UInt16
    private let fingerprintPrefix: String
    private let queue = DispatchQueue(label: "com.bounce.discovery")
    private var listener: NWListener?

    /// `fingerprintPrefix` is `Pairing.hexPrefix` of this Mac's certificate fingerprint, so the
    /// phone can tell which Mac answered before it connects.
    public init(tcpPort: UInt16 = 8765, fingerprintPrefix: String) {
        self.tcpPort = tcpPort
        self.fingerprintPrefix = fingerprintPrefix
    }

    /// `BOUNCE:<port>:<fingerprint prefix>`
    public static func reply(tcpPort: UInt16, fingerprintPrefix: String) -> String {
        "BOUNCE:\(tcpPort):\(fingerprintPrefix)"
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, self.listener == nil else { return }
            guard let port = NWEndpoint.Port(rawValue: Self.discoveryPort) else { return }
            let parameters = NWParameters.udp
            parameters.allowLocalEndpointReuse = true
            do {
                let listener = try NWListener(using: parameters, on: port)
                self.listener = listener
                listener.newConnectionHandler = { [weak self] connection in
                    self?.handle(connection)
                }
                listener.start(queue: self.queue)
            } catch {
                // Discovery is best effort; USB and manual IP still work.
                NSLog("Bounce discovery unavailable: \(error.localizedDescription)")
            }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.listener?.cancel()
            self?.listener = nil
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receiveMessage { [weak self] data, _, _, _ in
            guard let self else { return }
            guard
                let data,
                let text = String(data: data, encoding: .utf8),
                text.trimmingCharacters(in: .whitespacesAndNewlines) == "BOUNCE?"
            else {
                connection.cancel()
                return
            }
            let reply = Data(Self.reply(tcpPort: self.tcpPort, fingerprintPrefix: self.fingerprintPrefix).utf8)
            connection.send(content: reply, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
