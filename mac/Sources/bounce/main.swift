import Foundation
import AppKit
import BounceCore

// MARK: - Tiny argument parser

struct Options {
    var port: UInt16 = 8765
    var json = false
    var help = false

    static func parse(_ args: [String]) -> Options {
        var options = Options()
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--port", "-p":
                index += 1
                if index < args.count, let port = UInt16(args[index]) {
                    options.port = port
                }
            case "--json":
                options.json = true
            case "--help", "-h":
                options.help = true
            default:
                break
            }
            index += 1
        }
        return options
    }
}

let options = Options.parse(Array(CommandLine.arguments.dropFirst()))

if options.help {
    print("""
    Bounce — receive call alerts from your Android phone

    USAGE
      bounce [listen] [--port 8765] [--json]
      bounce --help

    USB
      adb reverse tcp:8765 tcp:8765
      then start the bridge in the Android app.

    WI-FI
      Keep the phone and Mac on the same network. The phone finds this
      listener automatically over UDP port 8766, or you can enter this
      Mac's IP address in the Android app.
    """)
    exit(0)
}

let timeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    return formatter
}()

let useColor = isatty(STDOUT_FILENO) == 1
func paint(_ text: String, _ code: String) -> String {
    useColor ? "\u{001B}[\(code)m\(text)\u{001B}[0m" : text
}

// Shared identity and trust store in ~/Library/Application Support/Bounce/ (same as the menu app).
// The CLI never opens pairing.
let identity: DeviceIdentity
do {
    identity = try DeviceIdentity.loadOrCreate(commonName: Host.current().localizedName ?? "Mac")
} catch {
    FileHandle.standardError.write(Data("error: cannot load TLS identity: \(error)\n".utf8))
    exit(1)
}
// `pairingOpen` keeps its default `{ false }`: only paired phones get past the TLS handshake.
let trust = TrustStore()
let server = BounceServer(port: options.port, identity: identity, trust: trust)
let discovery = DiscoveryResponder(tcpPort: options.port, fingerprintPrefix: Pairing.hexPrefix(identity.fingerprint))

server.onListening = { port in
    print("Bounce listening on 0.0.0.0:\(port)")
    print("USB:   adb reverse tcp:\(port) tcp:\(port)")
    print("Wi-Fi: phone discovers this Mac automatically (UDP 8766)")
    print("")
}

server.onClientsChanged = { count in
    if count > 0 {
        print(paint("● phone connected", "32"))
    } else {
        print(paint("○ waiting for phone…", "90"))
    }
}

server.onError = { message in
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
}

server.onMessage = { message, peer in
    if options.json {
        if let data = try? JSONEncoder().encode(message),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        return
    }

    let time = timeFormatter.string(from: Date())
    switch message.type {
    case "hello":
        let name = message.device ?? "Android"
        let version = message.android ?? "?"
        let transport = (message.transport ?? peer.transport).uppercased()
        print("[\(time)] \(paint("CONNECTED", "36"))  \(name) · Android \(version) · \(transport)")
    case "call":
        guard let state = message.state else { return }
        let number = PhoneNumber.pretty(message.number)
        switch state {
        case .ringing:
            print("[\(time)] \(paint("RINGING", "33"))  \(number)")
            NSSound.beep()
        case .answered:
            print("[\(time)] \(paint("ANSWERED", "32")) \(number)")
        case .missed:
            print("[\(time)] \(paint("MISSED", "31"))   \(number)")
        case .ended:
            let duration = message.durationSec.map { " · \(PhoneNumber.durationText($0))" } ?? ""
            print("[\(time)] \(paint("ENDED", "90"))    \(number)\(duration)")
        }
    case "notification":
        let app = message.app ?? "App"
        let detail = [message.title, message.body]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
        print("[\(time)] \(paint("NOTIFY", "35"))   \(app) · \(detail)")
    case "result":
        let action = message.action ?? "command"
        if message.ok == true {
            print("[\(time)] \(paint("DONE", "32"))     \(action)")
        } else {
            print("[\(time)] \(paint("FAILED", "31"))   \(action): \(message.message ?? "unknown error")")
        }
    default:
        break
    }
    fflush(stdout)
}

// Phones are paired in the menu app; pick up its changes every 5 s.
let trustQueue = DispatchQueue(label: "com.bounce.trust-reload")
var lastPairedCount: Int?
func reportTrust() {
    let count = trust.phones.count
    defer { lastPairedCount = count }
    guard count != lastPairedCount else { return }
    if count == 0 {
        print(paint("No paired phones — pair in the Bounce menu app", "33"))
    } else if lastPairedCount != nil {
        print("\(count) paired phone\(count == 1 ? "" : "s")")
    }
    fflush(stdout)
}
reportTrust()
let trustTimer = DispatchSource.makeTimerSource(queue: trustQueue)
trustTimer.schedule(deadline: .now() + 5, repeating: 5)
trustTimer.setEventHandler {
    trust.reload()
    reportTrust()
}
trustTimer.resume()

server.start()
discovery.start()

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let signalQueue = DispatchQueue(label: "com.bounce.signals")
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
sigint.setEventHandler {
    server.stop()
    discovery.stop()
    exit(0)
}
sigterm.setEventHandler {
    server.stop()
    discovery.stop()
    exit(0)
}
sigint.resume()
sigterm.resume()

dispatchMain()
