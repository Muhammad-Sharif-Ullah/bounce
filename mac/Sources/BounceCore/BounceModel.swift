import Foundation
import Combine

/// The current pairing session behind a lock, so the server queue can ask whether pairing is open
/// while the main thread replaces or clears it.
private final class SessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var session: PairingSession?

    func get() -> PairingSession? { lock.lock(); defer { lock.unlock() }; return session }
    func set(_ s: PairingSession?) { lock.lock(); session = s; lock.unlock() }
    func isOpen() -> Bool { get()?.isOpen() ?? false }
}

/// Observable state shared by the menu bar app and (optionally) other UIs.
/// How a pairing window ended, shown briefly in the window before it closes.
public enum PairingEnd: Equatable {
    /// A phone paired (its name).
    case paired(name: String)
    /// Pairing failed and the window closed (e.g. the code-attempt lockout).
    case failed(String)
    /// The window reached 0:00.
    case timedOut
}

public final class BounceModel: ObservableObject {
    @Published public private(set) var isListening = false
    @Published public private(set) var clientCount = 0
    /// Every phone seen since launch; connected ones first, then by first connection.
    @Published public private(set) var phones: [Phone] = []
    /// Live calls, at most one per phone, newest first.
    @Published public private(set) var activeCalls: [CallRecord] = []
    @Published public private(set) var history: [CallRecord] = []
    @Published public private(set) var notifications: [AppNotification] = []
    @Published public private(set) var unreadNotifications = 0
    @Published public private(set) var statusText = "Stopped"
    @Published public private(set) var lastError: String?
    @Published public private(set) var commandStatus: String?
    @Published public var soundEnabled: Bool {
        didSet { UserDefaults.standard.set(soundEnabled, forKey: Self.soundKey) }
    }
    /// The open pairing window, if any. Ends on expiry, on `closePairing()` or when a phone pairs.
    @Published public private(set) var pairing: PairingSession?
    /// How the last pairing window ended, set before `pairing` turns nil so the window can show it
    /// briefly. Nil while a window is open, and when it was closed on the Mac or by `stop()`.
    @Published public private(set) var pairingEnded: PairingEnd?
    /// A warning for the open pairing window (two phones tried to pair by code at once).
    @Published public private(set) var pairingWarning: String?
    /// A phone pairing by code: the code to show on the Mac until both sides confirm. Set only
    /// once the phone has revealed the nonce it committed to (see `CodeAttempt`).
    @Published public private(set) var pendingCode: (peerID: UUID, phoneFingerprint: Data, code: String, name: String)?
    /// File transfers in both directions, newest first. Updated on the main queue, at most
    /// 10 times a second per transfer while bytes move.
    @Published public private(set) var transfers: [FileTransfer] = []

    /// Fired exactly once when a call starts ringing.
    public var onRinging: ((CallRecord) -> Void)?
    /// Fired on every call state change, including ringing.
    public var onCallChanged: ((CallRecord) -> Void)?
    /// Fired when a new app notification arrives.
    public var onNotification: ((AppNotification) -> Void)?
    /// Fired once per file saved from a phone. Never opens the file.
    public var onFileReceived: ((FileTransfer) -> Void)?

    private static let soundKey = "bounce.soundEnabled"

    public let port: UInt16
    /// Nil only if the TLS identity could not be loaded; `start()` then reports the error.
    private let server: BounceServer?
    /// Nil if the identity could not be loaded or discovery is off.
    private let discovery: DiscoveryResponder?
    private let identityError: String?
    /// Connection (`Peer.id`) → phone id, set by `hello`.
    private var phoneByConnection: [UUID: String] = [:]
    /// Phone id → its newest live connection.
    private var connectionByPhone: [String: UUID] = [:]
    private var nextColorIndex = 0
    private var lastRingKey: String?
    private var lastRingAt: Date = .distantPast
    private var lastNotificationKey: String?
    private var lastNotificationAt: Date = .distantPast
    private var statusClearWork: DispatchWorkItem?

    /// Paired phones, shared with the CLI and the server's TLS verify block.
    let trust: TrustStore
    /// The Mac's certificate fingerprint; nil if the identity could not be loaded.
    private let macFingerprint: Data?
    /// The current session, readable from the server queue (`pairingOpen`).
    private let sessionBox = SessionBox()
    private var expiryWork: DispatchWorkItem?
    /// The one code pairing in progress, from its `pair` on (before `pendingCode` is set), so a
    /// second phone cannot race in while the first has not revealed its nonce yet.
    private struct CodeAttempt {
        let peerID: UUID
        let phoneFingerprint: Data
        let name: String
        /// The `deviceId` sent with `pair`.
        let deviceId: String?
        /// SHA-256 of the phone's nonce, from `pair`.
        let commit: Data
        /// The Mac's nonce, sent in `pair_code`.
        let macNonce: Data
        /// Set by the one accepted `pair_nonce`.
        var revealed = false
    }
    private var codeAttempt: CodeAttempt?
    /// Test hook: pairing messages sent to a phone (`pair_code`, `paired`, `pair_confirm`).
    var onPairingSend: ((BounceMessage, UUID) -> Void)?
    /// Source of the Mac's code-pairing nonce Nm; tests may fix it.
    var makeNonce: () -> Data = Pairing.newNonce
    /// Phone id → certificate fingerprint of its newest trusted connection.
    private var fingerprintByPhone: [String: Data] = [:]
    /// Transfers on file connections; saves into the download folder (`~/Downloads/Bounce`).
    let fileTransfers: FileTransferManager

    public convenience init(port: UInt16 = 8765) {
        // Shared identity and trust store in ~/Library/Application Support/Bounce/.
        self.init(port: port, identityDirectory: DeviceIdentity.defaultDirectory, trustURL: TrustStore.defaultURL)
    }

    /// `discovery: false` leaves UDP discovery off (tests, so they never bind the live app's port).
    /// `downloadFolder` defaults to `~/Downloads/Bounce`, created on demand.
    init(port: UInt16, identityDirectory: URL, trustURL: URL, discovery: Bool = true, downloadFolder: URL? = nil) {
        self.fileTransfers = FileTransferManager(folder: downloadFolder ?? FileTransferManager.defaultFolder)
        if UserDefaults.standard.object(forKey: Self.soundKey) == nil {
            soundEnabled = true
        } else {
            soundEnabled = UserDefaults.standard.bool(forKey: Self.soundKey)
        }
        self.port = port
        self.trust = TrustStore(fileURL: trustURL)
        do {
            let identity = try DeviceIdentity.loadOrCreate(directory: identityDirectory,
                                                           commonName: Host.current().localizedName ?? "Mac")
            let server = BounceServer(port: port, identity: identity, trust: trust)
            // Set once, before start(); the server queue reads it, the box keeps it thread-safe.
            let box = sessionBox
            server.pairingOpen = { box.isOpen() }
            self.server = server
            self.discovery = discovery
                ? DiscoveryResponder(tcpPort: port, fingerprintPrefix: Pairing.hexPrefix(identity.fingerprint))
                : nil
            self.macFingerprint = identity.fingerprint
            self.identityError = nil
        } catch {
            self.server = nil
            self.discovery = nil
            self.macFingerprint = nil
            self.identityError = "Cannot load TLS identity: \(error)"
        }
        loadTrustedPhones()
        wireServer()
        wireFiles()
    }

    public func start() {
        guard !isListening else { return }
        statusText = "Starting…"
        lastError = nil
        guard let server else {
            lastError = identityError
            statusText = "Error"
            return
        }
        // Part files left by a crash (not by transfers started from now on).
        let launched = Date()
        let files = fileTransfers
        DispatchQueue.global(qos: .utility).async { files.sweepStaleParts(createdBefore: launched) }
        server.start()
        discovery?.start()
    }

    public func stop() {
        endPairing(failure: nil)
        // Synchronous: on quit the process may exit before any async cleanup runs.
        fileTransfers.cancelAll(fingerprint: nil, synchronously: true)
        server?.stop()
        discovery?.stop()
        isListening = false
        clientCount = 0
        phoneByConnection.removeAll()
        connectionByPhone.removeAll()
        activeCalls.removeAll()
        for index in phones.indices { phones[index].isConnected = false }
        statusText = "Stopped"
    }

    /// Unpairs a phone: removes its trust, closes its connections and drops it from `phones`.
    public func forget(_ phoneID: String) {
        var fingerprints = trust.phones
            .filter { Self.phoneID(deviceId: $0.deviceId, name: $0.name) == phoneID }
            .compactMap { Self.data(hex: $0.fingerprint) }
        if let fp = fingerprintByPhone.removeValue(forKey: phoneID), !fingerprints.contains(fp) {
            fingerprints.append(fp)
        }
        for fp in fingerprints {
            trust.remove(fingerprint: Pairing.hex(fp))
            server?.closeAll(fingerprint: fp)
            fileTransfers.cancelAll(fingerprint: fp)
        }
        phones.removeAll { $0.id == phoneID }
        connectionByPhone[phoneID] = nil
        phoneByConnection = phoneByConnection.filter { $0.value != phoneID }
        let dropped = activeCalls.filter { $0.phoneID == phoneID }
        activeCalls.removeAll { $0.phoneID == phoneID }
        dropped.forEach { onCallChanged?($0) }
    }

    // MARK: - Pairing

    /// This Mac's name, as shown to phones.
    public var macName: String { Host.current().localizedName ?? "Mac" }

    /// Private IPv4 addresses (10/8, 172.16/12, 192.168/16) of interfaces that are up, Wi-Fi and
    /// Ethernet (`en*`) first, at most `PairingURL.maxHosts`: the QR code's hosts. VPN, public,
    /// loopback and link-local addresses are left out (see `PairingURL.qrHosts`).
    public var lanAddresses: [String] {
        var lan: [String] = []
        var other: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = pointer.pointee
            let flags = Int32(ifa.ifa_flags)
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if String(cString: ifa.ifa_name).hasPrefix("en") { lan.append(ip) } else { other.append(ip) }
        }
        return PairingURL.qrHosts(lan + other)
    }

    /// The `bounce://pair?…` URL for the QR code while pairing is open; nil when this Mac has no
    /// private IPv4 address to put in it (then only code pairing works).
    public var pairingURL: String? {
        guard let pairing else { return nil }
        return Self.qrURL(name: macName, hosts: lanAddresses, port: port,
                          fingerprint: pairing.macFingerprint, secret: pairing.secret)
    }

    /// The QR code's URL, or nil without hosts: a QR code with an empty `h` is never shown.
    static func qrURL(name: String, hosts: [String], port: UInt16, fingerprint: Data, secret: Data) -> String? {
        guard !hosts.isEmpty else { return nil }
        return PairingURL(name: name, hosts: hosts, port: port, fingerprint: fingerprint, secret: secret).string
    }

    /// Opens a 120 s pairing window, replacing any older one.
    public func openPairing() {
        openPairing(duration: 120)
    }

    func openPairing(duration: TimeInterval) {
        guard let macFingerprint else {
            lastError = identityError
            return
        }
        if pairing != nil { endPairing(failure: "Pairing restarted on the Mac") }
        pairingEnded = nil
        pairingWarning = nil
        let session = PairingSession(macFingerprint: macFingerprint, duration: duration)
        sessionBox.set(session)
        pairing = session
        let work = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, self.pairing === session else { return }
            self.endPairing(failure: "Pairing timed out", end: .timedOut)
        }
        expiryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    public func closePairing() {
        endPairing(failure: "Pairing cancelled on the Mac")
    }

    /// The Mac user confirms that the codes match. `peerID` and `code` are the values the dialog
    /// rendered; if the pending slot has changed since, nothing happens.
    public func confirmCode(peerID: UUID, code: String) {
        guard let pending = pendingCode, pending.peerID == peerID, pending.code == code else {
            NSLog("Bounce: ignoring code confirmation for a pairing that is no longer pending")
            return
        }
        guard let session = sessionBox.get(), session.isOpen() else {
            endPairing(failure: "Pairing timed out", end: .timedOut)
            return
        }
        sendPairing(BounceMessage(type: "pair_confirm", ok: true), to: pending.peerID)
        if session.confirm(phoneFingerprint: pending.phoneFingerprint, side: .mac) {
            completePairing(peerID: pending.peerID, fingerprint: pending.phoneFingerprint,
                            name: pending.name, deviceId: codeAttempt?.deviceId)
        }
    }

    /// The Mac user says the codes differ (or cancels): nothing is stored, the window stays open.
    public func rejectCode(peerID: UUID) {
        guard let pending = pendingCode, pending.peerID == peerID else {
            NSLog("Bounce: ignoring code rejection for a pairing that is no longer pending")
            return
        }
        sendPairing(BounceMessage(type: "pair_confirm", ok: false), to: pending.peerID)
        abortCodeAttempt(reason: "Code rejected on the Mac")
    }

    /// For tests: what the server's `pairingOpen` closure currently answers.
    func isPairingOpenForServer() -> Bool { sessionBox.isOpen() }

    private func handlePair(_ message: BounceMessage, peer: Peer) {
        guard let session = sessionBox.get(), session.isOpen() else {
            failPairing(peer, "Pairing is not open on this Mac")
            return
        }
        let name = message.device.flatMap { $0.isEmpty ? nil : $0 } ?? "Android device"
        switch message.mode {
        case "qr":
            guard let proof = message.proof.flatMap(Pairing.fromBase64url),
                  session.acceptQR(proof: proof, phoneFingerprint: peer.fingerprint) else {
                failPairing(peer, "Pairing failed: the QR code is invalid or expired")
                return
            }
            completePairing(peerID: peer.id, fingerprint: peer.fingerprint, name: name, deviceId: message.deviceId)
        case "code":
            // One code pairing at a time, pending from its `pair` on; one `pair` per attempt.
            if let attempt = codeAttempt {
                if attempt.peerID == peer.id {
                    failCodePairing(peer, "Pairing failed")
                } else {
                    // Two phones at once: one may be a MITM racing the real phone. Refuse the
                    // newcomer and abort the holder too (it counts), so neither code is approved.
                    failPairing(peer, Self.codeBusyMessage)
                    pairingWarning = Self.codeSquatWarning
                    abortCodeAttempt(reason: Self.codeBusyMessage)
                }
                return
            }
            guard let commit = message.commit.flatMap({ Pairing.fromBase64urlStrict($0, byteCount: 32) }) else {
                failPairing(peer, "Pairing failed")
                return
            }
            // Nm is fresh per attempt and sent only now, after both TLS identities are fixed and
            // the phone has committed to Np. No code is shown until the phone reveals Np.
            let macNonce = makeNonce()
            session.cancel(phoneFingerprint: peer.fingerprint)
            codeAttempt = CodeAttempt(peerID: peer.id, phoneFingerprint: peer.fingerprint, name: name,
                                      deviceId: message.deviceId, commit: commit, macNonce: macNonce)
            sendPairing(BounceMessage(type: "pair_code", nonce: Pairing.base64url(macNonce)), to: peer.id)
        default:
            failPairing(peer, "Unknown pairing mode")
        }
    }

    /// The phone reveals the nonce it committed to in `pair`. Accepted once, only from the phone
    /// holding the attempt, and only if SHA-256(nonce) equals the commit; then the code is shown.
    private func handlePairNonce(_ message: BounceMessage, peer: Peer) {
        guard let session = sessionBox.get(), session.isOpen() else {
            failPairing(peer, "Pairing is not open on this Mac")
            return
        }
        guard var attempt = codeAttempt, attempt.peerID == peer.id,
              attempt.phoneFingerprint == peer.fingerprint else {
            // Before `pair`, or from a phone other than the one pairing: leave that one alone.
            failPairing(peer, "No code pairing in progress")
            return
        }
        guard !attempt.revealed,
              let nonce = message.nonce.flatMap({ Pairing.fromBase64urlStrict($0, byteCount: Pairing.nonceLength) }),
              PairingSession.revealMatches(nonce: nonce, commit: attempt.commit) else {
            failCodePairing(peer, "Pairing failed")
            return
        }
        attempt.revealed = true
        codeAttempt = attempt
        pendingCode = (peerID: peer.id, phoneFingerprint: peer.fingerprint,
                       code: session.code(for: peer.fingerprint, phoneNonce: nonce, macNonce: attempt.macNonce),
                       name: attempt.name)
    }

    private func handlePairConfirm(_ message: BounceMessage, peer: Peer) {
        if message.ok != true, codeAttempt?.peerID == peer.id {
            abortCodeAttempt(reason: "Pairing cancelled on the phone")
            return
        }
        guard let pending = pendingCode, pending.peerID == peer.id,
              pending.phoneFingerprint == peer.fingerprint else {
            // A repeat after this phone already paired: it has had `paired ok:true`; stay quiet.
            if trust.isTrusted(peer.fingerprint) { return }
            // Also a confirm before `pair_nonce`: that ends this phone's attempt.
            failCodePairing(peer, "No code pairing in progress")
            return
        }
        guard let session = sessionBox.get(), session.isOpen() else {
            endPairing(failure: "Pairing timed out", end: .timedOut)
            return
        }
        guard message.ok == true else {
            abortCodeAttempt(reason: "Pairing cancelled on the phone")
            return
        }
        if session.confirm(phoneFingerprint: peer.fingerprint, side: .phone) {
            completePairing(peerID: peer.id, fingerprint: peer.fingerprint, name: pending.name,
                            deviceId: codeAttempt?.deviceId)
        }
    }

    private func failPairing(_ peer: Peer, _ reason: String) {
        NSLog("Bounce: pairing with %@ failed: %@", Pairing.hexPrefix(peer.fingerprint), reason)
        sendPairing(BounceMessage(type: "paired", ok: false, message: reason), to: peer.id, andClose: true)
    }

    private func failPairing(peerID: UUID, fingerprint: Data, _ reason: String) {
        NSLog("Bounce: pairing with %@ failed: %@", Pairing.hexPrefix(fingerprint), reason)
        sendPairing(BounceMessage(type: "paired", ok: false, message: reason), to: peerID, andClose: true)
    }

    /// Fails `peer`; if it holds the code attempt, that attempt is aborted (and counted).
    private func failCodePairing(_ peer: Peer, _ reason: String) {
        if codeAttempt?.peerID == peer.id {
            abortCodeAttempt(reason: reason)
        } else {
            failPairing(peer, reason)
        }
    }

    /// Ends the code attempt without success: forgets it, its shown code and the session's
    /// confirmations, and counts it against the window. Every attempt holds the slot only after it
    /// got `pair_code`, so only those count. The holder is told `reason` (nil: it is gone already).
    ///
    /// A MITM posing as the phone learns Nm, can compute the Mac's code and abort when it will
    /// not match the real phone's, then retry with a fresh Nm. So the
    /// `PairingSession.maxFailedCodeAttempts`-th failure closes the window visibly.
    private func abortCodeAttempt(reason: String?) {
        guard let attempt = codeAttempt else { return }
        let session = sessionBox.get()
        session?.cancel(phoneFingerprint: attempt.phoneFingerprint)
        let failures = session?.recordFailedCodeAttempt() ?? 0
        if failures >= PairingSession.maxFailedCodeAttempts {
            NSLog("Bounce: %d code pairing attempts failed; closing the pairing window", failures)
            // Tells the holder, then clears everything; the window shows why it closed.
            endPairing(failure: Self.codeLockoutMessage, end: .failed(Self.codeLockoutMessage))
            return
        }
        codeAttempt = nil
        if pendingCode != nil { pendingCode = nil }
        if let reason { failPairing(peerID: attempt.peerID, fingerprint: attempt.phoneFingerprint, reason) }
    }

    /// Sent to the phone whose failure used up the window's code attempts, and shown on the Mac.
    public static let codeLockoutMessage = "Pairing failed — open Pair a phone again"
    /// Sent to both phones when a second one sends `pair` while another holds the code slot.
    static let codeBusyMessage = "Another device is pairing with this Mac. Don't approve any code on the Mac; try again."
    /// Shown in the pairing window after that.
    public static let codeSquatWarning = "Two phones tried to pair at once — try again"

    private func sendPairing(_ message: BounceMessage, to peerID: UUID, andClose: Bool = false) {
        onPairingSend?(message, peerID)
        if andClose {
            server?.send(message, toAndClose: peerID)
        } else {
            server?.send(message, to: peerID)
        }
    }

    /// Stores the phone, ends the session, replies `paired ok` and then closes every pairing-only
    /// connection (including this one: the phone reconnects and is trusted on the new connection).
    private func completePairing(peerID: UUID, fingerprint: Data, name: String, deviceId: String?) {
        let deviceId = deviceId.flatMap { $0.isEmpty ? nil : $0 }
        let entry = TrustedPhone(fingerprint: Pairing.hex(fingerprint), name: name, deviceId: deviceId, pairedAt: Date())
        let replaced = trust.add(entry)
        let phoneID = Self.phoneID(deviceId: deviceId, name: name)
        if let replaced, replaced.fingerprint.lowercased() != entry.fingerprint,
           let old = Self.data(hex: replaced.fingerprint) {
            server?.closeAll(fingerprint: old)   // the reinstalled phone's old identity
        }
        if let replaced {
            let oldID = Self.phoneID(deviceId: replaced.deviceId, name: replaced.name)
            if oldID != phoneID { phones.removeAll { $0.id == oldID && !$0.isConnected } }
        }
        if let index = phones.firstIndex(where: { $0.id == phoneID }) {
            phones[index].name = name   // same Phone.id keeps its history and colour
        } else {
            phones.append(Phone(id: phoneID, name: name, android: "?", transport: "",
                                isConnected: false, connectedAt: .distantPast, colorIndex: nextColorIndex))
            nextColorIndex += 1
        }
        sortPhones()
        NSLog("Bounce: paired %@ (%@)", name, Pairing.hexPrefix(fingerprint))

        // A different phone waiting in the code slot (QR pair won the race) is told why it loses.
        let loser = codeAttempt.flatMap { $0.peerID == peerID ? nil : $0.peerID }
        pairingEnded = .paired(name: name)
        clearPairingState()
        let lost = BounceMessage(type: "paired", ok: false, message: "Another phone paired")
        let paired = BounceMessage(type: "paired", name: macName, ok: true)
        if let loser { onPairingSend?(lost, loser) }
        onPairingSend?(paired, peerID)
        guard let server else { return }
        let sent = DispatchGroup()
        if let loser {
            sent.enter()
            server.send(lost, to: loser) { sent.leave() }
        }
        sent.enter()
        server.send(paired, to: peerID) { sent.leave() }
        sent.notify(queue: .main) { server.closePairingOnly() }
    }

    /// Ends the session. If a code pairing was in progress and `failure` is given, that phone is
    /// told first; then every pairing-only connection is closed. `end` is published (before
    /// `pairing` turns nil) for the window to show; nil closes the window at once.
    private func endPairing(failure: String?, end: PairingEnd? = nil) {
        let pending = codeAttempt?.peerID
        pairingEnded = end
        clearPairingState()
        let reply = failure.map { BounceMessage(type: "paired", ok: false, message: $0) }
        if let reply, let pending { onPairingSend?(reply, pending) }
        guard let server else { return }
        if let reply, let pending {
            server.send(reply, to: pending) {
                server.closePairingOnly()
            }
        } else {
            server.closePairingOnly()
        }
    }

    private func clearPairingState() {
        expiryWork?.cancel()
        expiryWork = nil
        sessionBox.set(nil)
        if pairing != nil { pairing = nil }
        if pendingCode != nil { pendingCode = nil }
        if pairingWarning != nil { pairingWarning = nil }
        codeAttempt = nil
    }

    // MARK: - Trusted phones

    /// Paired phones appear in `phones` even while offline.
    private func loadTrustedPhones() {
        for entry in trust.phones {
            let id = Self.phoneID(deviceId: entry.deviceId, name: entry.name)
            guard !phones.contains(where: { $0.id == id }) else { continue }
            phones.append(Phone(id: id, name: entry.name, android: "?", transport: "",
                                isConnected: false, connectedAt: .distantPast, colorIndex: nextColorIndex))
            nextColorIndex += 1
        }
    }

    /// `Phone.id`: the phone's `deviceId`; older phone apps send none, so fall back to the name.
    static func phoneID(deviceId: String?, name: String) -> String {
        deviceId.flatMap { $0.isEmpty ? nil : $0 } ?? "name:\(name)"
    }

    static func data(hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let byte = UInt8(String(decoding: chars[i..<i + 2], as: UTF8.self), radix: 16) else { return nil }
            out.append(byte)
            i += 2
        }
        return out
    }

    public func clearHistory() {
        history.removeAll()
    }

    public func clearNotifications() {
        notifications.removeAll()
        unreadNotifications = 0
    }

    public func removeNotification(_ id: UUID) {
        notifications.removeAll { $0.id == id }
        unreadNotifications = min(unreadNotifications, notifications.count)
    }

    public func removeHistory(_ id: UUID) {
        history.removeAll { $0.id == id }
    }

    public func markNotificationsRead() {
        if unreadNotifications != 0 { unreadNotifications = 0 }
    }

    // MARK: - Phones

    public var connectedPhones: [Phone] { phones.filter(\.isConnected) }

    public func phone(_ id: String?) -> Phone? {
        guard let id else { return nil }
        return phones.first { $0.id == id }
    }

    /// Most relevant live call: a ringing one wins, then the newest.
    public var activeCall: CallRecord? {
        activeCalls.first { $0.state == .ringing } ?? activeCalls.first
    }

    public var ringingCalls: [CallRecord] { activeCalls.filter { $0.state == .ringing } }

    /// The only connected phone, or the newest one when several are connected.
    public var device: DeviceInfo? {
        connectedPhones.max { $0.connectedAt < $1.connectedAt }?.info
    }

    // MARK: - Phone commands

    public func answer(_ call: CallRecord) {
        send(BounceMessage(type: "command", action: "answer"), to: call.phoneID, status: "Answering…")
    }

    public func hangUp(_ call: CallRecord) {
        send(BounceMessage(type: "command", action: "hangup"), to: call.phoneID, status: "Hanging up…")
    }

    /// Dials `number` from `phoneID`, or from the only/newest connected phone when nil.
    public func callBack(_ number: String, from phoneID: String? = nil) {
        guard !number.isEmpty else { return }
        let target = phoneID ?? defaultPhoneID
        send(BounceMessage(type: "command", number: number, action: "dial"), to: target, status: "Calling…")
    }

    public func reply(to item: AppNotification, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !item.notificationKey.isEmpty else {
            showCommandStatus("This notification cannot be replied to")
            return
        }
        send(BounceMessage(type: "reply", key: item.notificationKey, text: trimmed),
             to: item.phoneID ?? defaultPhoneID, status: "Sending reply…")
    }

    private var defaultPhoneID: String? {
        connectedPhones.max { $0.connectedAt < $1.connectedAt }?.id
    }

    private func send(_ message: BounceMessage, to phoneID: String?, status: String) {
        guard let phoneID, let connection = connectionByPhone[phoneID] else {
            let name = phone(phoneID)?.name
            showCommandStatus(name.map { "\($0) is not connected" } ?? "Phone is not connected")
            return
        }
        showCommandStatus(status)
        server?.send(message, to: connection)
    }

    private func showCommandStatus(_ text: String) {
        statusClearWork?.cancel()
        commandStatus = text
        let work = DispatchWorkItem { [weak self] in
            self?.commandStatus = nil
        }
        statusClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    public var isConnected: Bool { clientCount > 0 }

    public var connectionSummary: String {
        let connected = connectedPhones
        switch connected.count {
        case 0: return isConnected ? "Connecting…" : "Waiting for phone"
        case 1: return connected[0].transport.lowercased() == "usb" ? "Connected over USB" : "Connected over Wi-Fi"
        default: return "\(connected.count) phones connected"
        }
    }

    // MARK: - Server wiring

    private func wireServer() {
        guard let server else { return }
        server.onListening = { [weak self] _ in
            self?.isListening = true
            self?.statusText = "Listening on port \(self?.port ?? 0)"
        }
        server.onClientsChanged = { [weak self] count in
            guard let self else { return }
            self.clientCount = count
            self.statusText = count == 0 ? "Waiting for phone" : "Phone connected"
        }
        server.onDisconnected = { [weak self] connection in
            self?.connectionClosed(connection)
        }
        server.onError = { [weak self] message in
            self?.lastError = message
            self?.statusText = "Error"
        }
        server.onMessage = { [weak self] message, peer in
            self?.ingest(message, peer: peer)
        }
        server.onFileConnection = { [weak self] file in
            guard let self else { file.cancel(); return }
            self.acceptFileConnection(file)
        }
    }

    // MARK: - Files

    private func wireFiles() {
        fileTransfers.onChange = { [weak self] list in self?.transfers = list }
        fileTransfers.onReceived = { [weak self] transfer in self?.onFileReceived?(transfer) }
        fileTransfers.onCancelledByMac = { [weak self] row in
            guard let self, let connection = self.connectionByPhone[row.phoneID] else { return }
            self.server?.send(BounceMessage(type: "file_cancel", id: row.offerID, index: row.index), to: connection)
        }
    }

    /// Takes over a trusted file connection (`file_push` / `file_fetch`). Internal for tests.
    func acceptFileConnection(_ channel: FileChannel) {
        // The server checked trust at the handshake; a phone forgotten since is turned away.
        guard trust.isTrusted(channel.peer.fingerprint) else {
            channel.cancel()
            return
        }
        fileTransfers.handle(channel, phoneID: phoneID(forFingerprint: channel.peer.fingerprint))
    }

    /// The phone a certificate belongs to: from its `hello`, else from the trust store.
    private func phoneID(forFingerprint fp: Data) -> String {
        if let id = fingerprintByPhone.first(where: { $0.value == fp })?.key { return id }
        if let entry = trust.entry(for: fp) { return Self.phoneID(deviceId: entry.deviceId, name: entry.name) }
        return "fp:\(Pairing.hexPrefix(fp))"
    }

    /// Offers `urls` (regular files only) to a connected phone with `file_offer`. The phone
    /// fetches each on its own connection within 10 minutes; only that phone can fetch them.
    public func sendFiles(_ urls: [URL], to phoneID: String) {
        guard let connection = connectionByPhone[phoneID], let fp = fingerprintByPhone[phoneID] else {
            showCommandStatus("\(phone(phoneID)?.name ?? "Phone") is not connected")
            return
        }
        let (offer, folders) = fileTransfers.makeOffer(urls: urls, phoneID: phoneID, fingerprint: fp)
        if folders > 0 {
            showCommandStatus("Skipped \(folders) folder\(folders == 1 ? "" : "s") (send files, not folders)")
        } else if offer == nil {
            showCommandStatus("Only files can be sent")
        }
        if let offer { server?.send(offer, to: connection) }
    }

    /// Cancels a transfer and closes its file connection. The phone is told with `file_cancel`
    /// only if the transfer really ended cancelled (see `onCancelledByMac`).
    public func cancelTransfer(_ id: String) {
        fileTransfers.cancel(id)
    }

    /// Removes finished, failed and cancelled rows from `transfers`.
    public func clearFinishedTransfers() {
        fileTransfers.clearFinished()
    }

    /// The phone files go to by default: the only or newest connected phone.
    public var defaultFilePhoneID: String? { defaultPhoneID }

    /// Internal (not private) so tests can simulate a phone that disconnects.
    func connectionClosed(_ connection: UUID) {
        // Closing before success counts as a failed code attempt (see `abortCodeAttempt`).
        if codeAttempt?.peerID == connection { abortCodeAttempt(reason: nil) }
        guard let phoneID = phoneByConnection.removeValue(forKey: connection) else { return }
        // A newer connection from the same phone may already have replaced this one.
        guard connectionByPhone[phoneID] == connection else { return }
        connectionByPhone[phoneID] = nil
        if let index = phones.firstIndex(where: { $0.id == phoneID }) {
            phones[index].isConnected = false
        }
        sortPhones()
        let dropped = activeCalls.filter { $0.phoneID == phoneID }
        activeCalls.removeAll { $0.phoneID == phoneID }
        dropped.forEach { onCallChanged?($0) }
    }

    private func sortPhones() {
        phones.sort {
            if $0.isConnected != $1.isConnected { return $0.isConnected }
            return $0.colorIndex < $1.colorIndex
        }
    }

    // MARK: - Protocol handling

    func ingest(_ message: BounceMessage, peer: Peer) {
        switch message.type {
        case "pair":
            handlePair(message, peer: peer)
            return
        case "pair_nonce":
            handlePairNonce(message, peer: peer)
            return
        case "pair_confirm":
            handlePairConfirm(message, peer: peer)
            return
        default:
            // The server only admits these from trusted connections; this also drops lines that
            // were already queued when the phone was forgotten.
            guard trust.isTrusted(peer.fingerprint) else { return }
        }
        switch message.type {
        case "hello":
            registerPhone(message, peer: peer)
        case "call":
            guard let state = message.state else { return }
            applyCall(state: state, message: message, peer: peer)
        case "battery":
            updateBattery(message, phoneID: phoneByConnection[peer.id])
        case "notification":
            applyNotification(message, peer: peer)
        case "file_cancel":
            if let id = message.id {
                fileTransfers.phoneCancelled(offerID: id, index: message.index, fingerprint: peer.fingerprint)
            }
        case "result":
            let action = message.action ?? "command"
            let prefix = phones.count > 1 ? (phone(phoneByConnection[peer.id])?.name).map { "\($0): " } ?? "" : ""
            if message.ok == true {
                showCommandStatus(prefix + (action == "reply" ? "Reply sent" : "Done"))
            } else {
                showCommandStatus(prefix + (message.message ?? "Command failed"))
            }
        default:
            break
        }
    }

    private func registerPhone(_ message: BounceMessage, peer: Peer) {
        let name = message.device ?? "Android device"
        // The deviceId stored at pairing wins over the one claimed in hello, so a paired phone
        // cannot pose as another. Older phone apps send no deviceId: fall back to the model name.
        let pairedId = trust.entry(for: peer.fingerprint)?.deviceId.flatMap { $0.isEmpty ? nil : $0 }
        let phoneID = Self.phoneID(deviceId: pairedId ?? message.deviceId, name: name)
        fingerprintByPhone[phoneID] = peer.fingerprint
        phoneByConnection[peer.id] = phoneID
        connectionByPhone[phoneID] = peer.id
        let transport = message.transport ?? peer.transport
        if let index = phones.firstIndex(where: { $0.id == phoneID }) {
            phones[index].name = name
            phones[index].android = message.android ?? phones[index].android
            phones[index].transport = transport
            phones[index].isConnected = true
            phones[index].connectedAt = Date()
        } else {
            phones.append(Phone(id: phoneID, name: name, android: message.android ?? "?",
                                transport: transport, colorIndex: nextColorIndex))
            nextColorIndex += 1
        }
        sortPhones()
        updateBattery(message, phoneID: phoneID)
        statusText = "Phone connected"
    }

    private func updateBattery(_ message: BounceMessage, phoneID: String?) {
        guard let level = message.battery,
              let index = phones.firstIndex(where: { $0.id == phoneID }) else { return }
        phones[index].battery = max(0, min(100, level))
        phones[index].charging = message.charging ?? false
    }

    /// The phone behind a connection; events before `hello` get a temporary id.
    private func phoneID(for peer: Peer) -> String {
        phoneByConnection[peer.id] ?? "conn:\(peer.id.uuidString)"
    }

    private func applyCall(state: CallState, message: BounceMessage, peer: Peer) {
        let transport = message.transport ?? peer.transport
        let phoneID = phoneID(for: peer)
        let deviceName = phone(phoneID)?.name
        let number = (message.number?.isEmpty == false ? message.number! : "Unknown number")
        let startedAt = message.ts.map { Date(timeIntervalSince1970: $0) } ?? Date()
        let photo = message.photo.flatMap { Data(base64Encoded: $0) }

        switch state {
        case .ringing:
            let key = "\(phoneID)|\(number)|\(Int(startedAt.timeIntervalSince1970))"
            if key == lastRingKey, Date().timeIntervalSince(lastRingAt) < 5 { return }
            lastRingKey = key
            lastRingAt = Date()

            let record = CallRecord(
                number: number,
                name: message.name,
                state: .ringing,
                startedAt: startedAt,
                device: deviceName,
                phoneID: phoneID,
                transport: transport,
                photo: photo
            )
            activeCalls.removeAll { $0.phoneID == phoneID }
            activeCalls.insert(record, at: 0)
            history.insert(record, at: 0)
            trimHistory()
            onRinging?(record)
            onCallChanged?(record)

        case .answered, .ended, .missed:
            guard var record = activeCalls.first(where: { $0.phoneID == phoneID }) else {
                // Bridge started mid-call: synthesise a record.
                let fallback = CallRecord(
                    number: number,
                    name: message.name,
                    state: state,
                    startedAt: startedAt,
                    endedAt: state == .answered ? nil : Date(),
                    duration: message.durationSec,
                    device: deviceName,
                    phoneID: phoneID,
                    transport: transport,
                    photo: photo
                )
                if state == .answered {
                    activeCalls.insert(fallback, at: 0)
                }
                history.insert(fallback, at: 0)
                trimHistory()
                onCallChanged?(fallback)
                return
            }

            record.state = state
            record.duration = message.durationSec ?? record.duration
            if record.name == nil, let name = message.name, !name.isEmpty {
                record.name = name
            }
            if record.photo == nil, let photo {
                record.photo = photo
            }
            if state == .answered {
                if let index = activeCalls.firstIndex(where: { $0.id == record.id }) {
                    activeCalls[index] = record
                }
            } else {
                record.endedAt = Date()
                activeCalls.removeAll { $0.id == record.id }
            }
            if let index = history.firstIndex(where: { $0.id == record.id }) {
                history[index] = record
            } else {
                history.insert(record, at: 0)
            }
            trimHistory()
            onCallChanged?(record)
        }
    }

    private func applyNotification(_ message: BounceMessage, peer: Peer) {
        let app = message.app?.isEmpty == false ? message.app! : "App"
        let title = message.title ?? ""
        let body = message.body ?? ""
        guard !title.isEmpty || !body.isEmpty else { return }
        let phoneID = phoneID(for: peer)

        let key = "\(phoneID)|\(message.package ?? app)|\(message.key ?? "" )|\(title)|\(body)"
        if key == lastNotificationKey, Date().timeIntervalSince(lastNotificationAt) < 5 { return }
        lastNotificationKey = key
        lastNotificationAt = Date()

        let item = AppNotification(
            app: app,
            packageName: message.package ?? "",
            title: title,
            body: body,
            receivedAt: message.ts.map { Date(timeIntervalSince1970: $0) } ?? Date(),
            notificationKey: message.key ?? "",
            canReply: message.canReply ?? false,
            iconData: message.icon.flatMap { Data(base64Encoded: $0) },
            phoneID: phoneID,
            device: phone(phoneID)?.name
        )
        notifications.insert(item, at: 0)
        if notifications.count > 100 {
            notifications.removeLast(notifications.count - 100)
        }
        unreadNotifications += 1
        onNotification?(item)
    }

    private func trimHistory() {
        if history.count > 100 {
            history.removeLast(history.count - 100)
        }
    }
}
