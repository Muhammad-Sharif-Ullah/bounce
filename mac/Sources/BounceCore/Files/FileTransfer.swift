import Foundation
import UniformTypeIdentifiers

/// One file moving between the Mac and a phone, as shown in the Files tab.
public struct FileTransfer: Identifiable, Equatable, Sendable {
    public enum Direction: Sendable { case toMac, toPhone }
    public enum State: Equatable, Sendable {
        case queued
        case active
        /// The saved file for `.toMac`; nil for `.toPhone`.
        case done(URL?)
        case failed(String)
        case cancelled

        public var isFinished: Bool {
            switch self {
            case .queued, .active: return false
            case .done, .failed, .cancelled: return true
            }
        }
    }

    /// `"\(offerID)/\(index)"`.
    public let id: String
    public let offerID: String
    public let index: Int
    public var name: String
    public var size: Int64
    public var direction: Direction
    public var phoneID: String
    public var transferred: Int64 = 0
    public var state: State = .queued
    public var startedAt: Date?

    public init(offerID: String, index: Int, name: String, size: Int64, direction: Direction,
                phoneID: String, transferred: Int64 = 0, state: State = .queued, startedAt: Date? = nil) {
        self.id = "\(offerID)/\(index)"
        self.offerID = offerID
        self.index = index
        self.name = name
        self.size = size
        self.direction = direction
        self.phoneID = phoneID
        self.transferred = transferred
        self.state = state
        self.startedAt = startedAt
    }

    /// 0…1.
    public var fraction: Double {
        guard size > 0 else { return state == .active || state.isFinished ? 1 : 0 }
        return min(1, Double(transferred) / Double(size))
    }
}

/// A file connection as the transfer logic sees it (`FileConnection` in production, a fake in tests).
protocol FileChannel: AnyObject {
    var peer: Peer { get }
    var header: BounceMessage { get }
    /// Delivers at most `max` bytes, `isComplete` at end of stream, or an error.
    func receive(max: Int, _ cb: @escaping (Data?, Bool, Error?) -> Void)
    /// `done` runs once the stack has taken the bytes.
    func send(_ d: Data, done: @escaping (Error?) -> Void)
    func cancel()
}

extension FileConnection: FileChannel {}

/// File transfers on file connections (spec: "File sharing"). Lives on the main queue; every job
/// does its disk and socket work on its own serial queue and reports back here.
///
/// - Phone → Mac (`file_push`): saved to the download folder through a hidden part file, then
///   quarantined; replied `file_done`.
/// - Mac → phone: `makeOffer` creates the offer sent on the control connection; a `file_fetch`
///   from the **same phone** (certificate fingerprint) within `offerLifetime` is served.
final class FileTransferManager {
    static let chunkSize = 256 * 1024
    static let quarantineAttribute = "com.apple.quarantine"

    private(set) var transfers: [FileTransfer] = []
    /// Main queue, after every change to `transfers`.
    var onChange: (([FileTransfer]) -> Void)?
    /// Main queue, once per file saved on the Mac.
    var onReceived: ((FileTransfer) -> Void)?
    /// Main queue, when a transfer the Mac cancelled (`cancel(_:)`) really ended cancelled, so the
    /// phone can be told with `file_cancel`. Not fired if it finished first.
    var onCancelledByMac: ((FileTransfer) -> Void)?

    let folder: DownloadFolder
    var offerLifetime: TimeInterval = 600
    var maxConnectionsPerPeer = 8
    /// Fails a connection that moves no bytes for this long.
    var idleTimeout: TimeInterval = 60
    var now: () -> Date = Date.init
    /// Free bytes for important usage on the download folder's volume; nil if unknown.
    var availableCapacity: (URL) -> Int64? = FileTransferManager.importantUsageCapacity
    static let maxRows = 200

    private struct OfferedFile { let url: URL; let size: Int64 }
    private struct Offer {
        let fingerprint: Data
        let phoneID: String
        let expires: Date
        var files: [Int: OfferedFile]
    }
    private var offers: [String: Offer] = [:]
    private var jobs: [String: TransferJob] = [:]
    private var connectionsByPeer: [Data: Int] = [:]
    /// Transfers the Mac asked to cancel, until their job ends.
    private var macCancels: Set<String> = []

    init(folder: URL) {
        self.folder = DownloadFolder(url: folder)
    }

    static var defaultFolder: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Bounce", isDirectory: true)
    }

    /// Read from a fresh URL each time: resource values are cached per URL instance.
    static func importantUsageCapacity(_ url: URL) -> Int64? {
        var fresh = URL(fileURLWithPath: url.path, isDirectory: true)
        fresh.removeAllCachedResourceValues()
        return try? fresh.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    /// Bytes still to arrive for every push in progress: space already promised to them.
    private var reservedBytes: Int64 {
        transfers.reduce(0) { sum, t in
            guard t.direction == .toMac, jobs[t.id] != nil else { return sum }
            return sum + max(0, t.size - t.transferred)
        }
    }

    /// Hidden part files are `.<final name>.<8 lowercase hex>.part` (see `PartFile`).
    static func isPartFileName(_ name: String) -> Bool {
        name.range(of: #"^\..+\.[0-9a-f]{8}\.part$"#, options: .regularExpression) != nil
    }

    /// Deletes part files left by a crash: only regular files matching our exact hidden pattern,
    /// created before `date` (so a transfer started since is never touched). Placeholders and
    /// everything else stay: they cannot be told apart from the user's own files.
    @discardableResult
    func sweepStaleParts(createdBefore date: Date) -> [String] {
        let dir = folder.url
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var removed: [String] = []
        for name in names where Self.isPartFileName(name) {
            let path = dir.appendingPathComponent(name).path
            var st = stat()
            guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { continue }
            let born = Date(timeIntervalSince1970: TimeInterval(st.st_birthtimespec.tv_sec)
                            + TimeInterval(st.st_birthtimespec.tv_nsec) / 1e9)
            guard born < date, unlink(path) == 0 else { continue }
            removed.append(name)
        }
        if !removed.isEmpty { NSLog("Bounce: removed %d stale part file(s)", removed.count) }
        return removed
    }

    func activeConnections(for fingerprint: Data) -> Int { connectionsByPeer[fingerprint] ?? 0 }

    // MARK: - Incoming file connections

    func handle(_ channel: FileChannel, phoneID: String) {
        let fp = channel.peer.fingerprint
        guard activeConnections(for: fp) < maxConnectionsPerPeer else {
            Self.refuse(channel, "Too many transfers")
            return
        }
        switch channel.header.type {
        case "file_push": receive(channel, phoneID: phoneID)
        case "file_fetch": serve(channel)
        default: channel.cancel()
        }
    }

    private func receive(_ channel: FileChannel, phoneID: String) {
        let h = channel.header
        guard let offerID = h.id, !offerID.isEmpty, offerID.utf8.count <= 128,
              let index = h.index, index >= 0, let size = h.size, size >= 0 else {
            Self.refuse(channel, "Bad file header")
            return
        }
        let id = "\(offerID)/\(index)"
        if jobs[id] != nil || transfers.contains(where: { $0.id == id && !$0.state.isFinished }) {
            Self.refuse(channel, "Duplicate transfer")
            return
        }
        let name = FileName.sanitize(h.name ?? "file")
        let row = FileTransfer(offerID: offerID, index: index, name: name, size: size, direction: .toMac,
                               phoneID: phoneID, state: .active, startedAt: now())
        let job = ReceiveJob(id: id, channel: channel, size: size, rawName: h.name ?? "file", folder: folder,
                             capacity: availableCapacity, reserved: reservedBytes, idleTimeout: idleTimeout)
        start(job, row: row)
    }

    private func serve(_ channel: FileChannel) {
        let h = channel.header
        guard let offerID = h.id, let index = h.index,
              let offer = offers[offerID], offer.fingerprint == channel.peer.fingerprint,
              now() < offer.expires, let file = offer.files[index] else {
            Self.refuse(channel, "Unknown file")
            return
        }
        let id = "\(offerID)/\(index)"
        guard jobs[id] == nil, var row = transfers.first(where: { $0.id == id }), row.state == .queued else {
            Self.refuse(channel, "Unknown file")
            return
        }
        // Served once.
        offers[offerID]?.files[index] = nil
        if offers[offerID]?.files.isEmpty == true { offers[offerID] = nil }
        row.state = .active
        row.startedAt = now()
        let job = SendJob(id: id, channel: channel, url: file.url, idleTimeout: idleTimeout)
        start(job, row: row)
    }

    private func start(_ job: TransferJob, row: FileTransfer) {
        let fp = job.channel.peer.fingerprint
        connectionsByPeer[fp, default: 0] += 1
        jobs[job.id] = job
        upsert(row)
        job.onProgress = { [weak self] id, bytes in self?.progress(id, bytes) }
        job.onSize = { [weak self] id, size in self?.update(id) { $0.size = size } }
        job.onEnd = { [weak self] job, state, bytes in self?.ended(job, state: state, bytes: bytes) }
        job.start()
    }

    private func progress(_ id: String, _ bytes: Int64) {
        update(id) { if $0.state == .active { $0.transferred = bytes } }
    }

    private func ended(_ job: TransferJob, state: FileTransfer.State, bytes: Int64) {
        guard jobs[job.id] === job else { return }
        jobs[job.id] = nil
        let macCancelled = macCancels.remove(job.id) != nil
        let fp = job.channel.peer.fingerprint
        let left = (connectionsByPeer[fp] ?? 1) - 1
        connectionsByPeer[fp] = left > 0 ? left : nil
        update(job.id) {
            $0.transferred = bytes
            $0.state = state
            if case .done(let url?) = state { $0.name = url.lastPathComponent }   // e.g. "name (1).ext"
        }
        guard let row = transfers.first(where: { $0.id == job.id }) else { return }
        if case .done = state, row.direction == .toMac {
            onReceived?(row)
        }
        if state == .cancelled, macCancelled {
            onCancelledByMac?(row)
        }
    }

    // MARK: - Offers (Mac → phone)

    /// Builds a `file_offer` for the regular files in `urls`, adds them as queued rows and keeps
    /// the URLs for a `file_fetch` from the phone with `fingerprint`. Nil if there is nothing to send.
    func makeOffer(urls: [URL], phoneID: String, fingerprint: Data) -> (offer: BounceMessage?, skippedFolders: Int) {
        var entries: [FileEntry] = []
        var files: [Int: OfferedFile] = [:]
        var folders = 0
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]),
                  values.isRegularFile == true else {
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { folders += 1 }
                continue
            }
            let size = Int64(values.fileSize ?? 0)
            let index = entries.count
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            entries.append(FileEntry(index: index, name: url.lastPathComponent, size: size, mime: mime))
            files[index] = OfferedFile(url: url, size: size)
        }
        guard !entries.isEmpty else { return (nil, folders) }
        let offerID = UUID().uuidString.lowercased()
        offers[offerID] = Offer(fingerprint: fingerprint, phoneID: phoneID,
                                expires: now().addingTimeInterval(offerLifetime), files: files)
        for e in entries.reversed() {
            upsert(FileTransfer(offerID: offerID, index: e.index, name: e.name, size: e.size,
                                direction: .toPhone, phoneID: phoneID))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + offerLifetime) { [weak self] in
            self?.expire(offerID)
        }
        return (BounceMessage(type: "file_offer", id: offerID, files: entries), folders)
    }

    private func expire(_ offerID: String) {
        guard let offer = offers.removeValue(forKey: offerID) else { return }
        for index in offer.files.keys {
            update("\(offerID)/\(index)") { if $0.state == .queued { $0.state = .failed("Offer expired") } }
        }
    }

    // MARK: - Cancel

    /// Cancels on the Mac. A queued offer is cancelled at once; a running job ends through its
    /// own exit, so a transfer that finished first stays done. `onCancelledByMac` fires only for
    /// a transfer that really ended cancelled.
    func cancel(_ id: String) {
        guard let row = transfers.first(where: { $0.id == id }), !row.state.isFinished else { return }
        if jobs[id] != nil { macCancels.insert(id) }
        stop(id, row: row)
        if jobs[id] == nil { onCancelledByMac?(transfers.first { $0.id == id } ?? row) }
    }

    /// `file_cancel` from the phone with `fingerprint`; a nil index cancels the whole offer.
    func phoneCancelled(offerID: String, index: Int?, fingerprint: Data) {
        for row in transfers where row.offerID == offerID && !row.state.isFinished
            && (index == nil || row.index == index) {
            if let job = jobs[row.id] {
                guard job.channel.peer.fingerprint == fingerprint else { continue }
            } else {
                guard offers[offerID]?.fingerprint == fingerprint else { continue }
            }
            stop(row.id, row: row)
        }
    }

    /// Cancels every transfer of the phone with `fingerprint`, or all of them when nil.
    /// `synchronously`: each job's part file is gone when this returns (quit). Safe from main:
    /// job queues never wait on the main queue.
    func cancelAll(fingerprint: Data?, synchronously: Bool = false) {
        for (_, job) in jobs where fingerprint == nil || job.channel.peer.fingerprint == fingerprint {
            if synchronously { job.cancelNow() } else { job.cancel() }
        }
        for (offerID, offer) in offers where fingerprint == nil || offer.fingerprint == fingerprint {
            offers[offerID] = nil
            for index in offer.files.keys {
                update("\(offerID)/\(index)") { if $0.state == .queued { $0.state = .cancelled } }
            }
        }
    }

    private func stop(_ id: String, row: FileTransfer) {
        if let job = jobs[id] {
            job.cancel()   // the job's single exit reports the final state through onEnd
        } else {
            offers[row.offerID]?.files[row.index] = nil
            if offers[row.offerID]?.files.isEmpty == true { offers[row.offerID] = nil }
            update(id) { $0.state = .cancelled }
        }
    }

    /// Drops finished rows.
    func clearFinished() {
        transfers.removeAll { $0.state.isFinished }
        onChange?(transfers)
    }

    // MARK: - Rows

    private func upsert(_ row: FileTransfer) {
        if let i = transfers.firstIndex(where: { $0.id == row.id }) {
            transfers[i] = row
        } else {
            transfers.insert(row, at: 0)
            if transfers.count > Self.maxRows, let last = transfers.lastIndex(where: { $0.state.isFinished }) {
                transfers.remove(at: last)
            }
        }
        onChange?(transfers)
    }

    private func update(_ id: String, _ change: (inout FileTransfer) -> Void) {
        guard let i = transfers.firstIndex(where: { $0.id == id }) else { return }
        let before = transfers[i]
        change(&transfers[i])
        if transfers[i] != before { onChange?(transfers) }
    }

    // MARK: - Helpers

    /// Replies `file_done ok:false` on a connection that gets no job, then closes it.
    static func refuse(_ channel: FileChannel, _ message: String) {
        NSLog("Bounce: file connection from %@ refused: %@", Pairing.hexPrefix(channel.peer.fingerprint), message)
        channel.send(BounceMessage(type: "file_done", ok: false, message: message).encodedLine()) { _ in
            channel.cancel()
        }
    }

    /// Marks `url` as downloaded from the internet, so Gatekeeper checks it before it runs.
    static func quarantine(_ url: URL) -> Bool {
        let value = String(format: "0081;%08x;Bounce;", UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)))
            + UUID().uuidString
        return value.withCString { setxattr(url.path, quarantineAttribute, $0, strlen($0), 0, 0) == 0 }
    }

    static func quarantineValue(_ url: URL) -> String? {
        let n = getxattr(url.path, quarantineAttribute, nil, 0, 0, 0)
        guard n > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: n)
        guard getxattr(url.path, quarantineAttribute, &buf, n, 0, 0) == n else { return nil }
        return String(decoding: buf, as: UTF8.self)
    }
}

// MARK: - Jobs

/// One file connection. All mutable state is touched only on `queue`; callbacks go to main.
class TransferJob {
    let id: String
    let channel: FileChannel
    let queue: DispatchQueue
    var onProgress: ((String, Int64) -> Void)?
    var onSize: ((String, Int64) -> Void)?
    var onEnd: ((TransferJob, FileTransfer.State, Int64) -> Void)?

    var bytes: Int64 = 0
    private(set) var ended = false
    /// False once raw bytes may be on the wire (after `file_data`): a `file_done` line would land
    /// inside the phone's data stream, so failures then just close.
    var canReply = true
    private var lastReport: UInt64 = 0
    private var lastActivity = DispatchTime.now()
    private var idleTimer: DispatchSourceTimer?
    private let idleTimeout: TimeInterval
    static let reportInterval: UInt64 = 100_000_000   // 10 Hz

    init(id: String, channel: FileChannel, idleTimeout: TimeInterval) {
        self.id = id
        self.channel = channel
        self.idleTimeout = idleTimeout
        self.queue = DispatchQueue(label: "com.bounce.file.\(id)")
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let tick = max(0.05, min(idleTimeout / 4, 5))
        timer.schedule(deadline: .now() + tick, repeating: tick)
        timer.setEventHandler { [weak self] in
            guard let self, !self.ended else { return }
            let idle = Double(DispatchTime.now().uptimeNanoseconds - self.lastActivity.uptimeNanoseconds) / 1e9
            if idle > self.idleTimeout { self.fail("Timed out") }
        }
        timer.resume()
        idleTimer = timer
        queue.async { self.begin() }
    }

    /// Subclasses: first step, on `queue`.
    func begin() {}
    /// Subclasses: release resources (part file, file handle), on `queue`. Called once.
    func cleanUp(success: Bool) {}

    func cancel() {
        queue.async { self.finish(.cancelled, reply: nil) }
    }

    /// Cancels and cleans up before returning (used on quit, when async work may never run).
    /// Never call from `queue`. Job queues never sync to main, so calling from main cannot deadlock.
    func cancelNow() {
        queue.sync { self.finish(.cancelled, reply: nil) }
    }

    func touch() { lastActivity = .now() }

    /// At most 10 progress reports per second.
    func report(force: Bool = false) {
        let t = DispatchTime.now().uptimeNanoseconds
        guard force || t - lastReport >= Self.reportInterval else { return }
        lastReport = t
        let bytes = self.bytes, id = self.id
        DispatchQueue.main.async { [weak self] in self?.onProgress?(id, bytes) }
    }

    func fail(_ message: String, reply: Bool = true) {
        let line = reply && canReply ? BounceMessage(type: "file_done", ok: false, message: message) : nil
        finish(.failed(message), reply: line)
    }

    /// Ends the job once: cleans up, sends `reply` if any, closes the connection, reports `state`.
    func finish(_ state: FileTransfer.State, reply: BounceMessage?) {
        guard !ended else { return }
        ended = true
        idleTimer?.cancel()
        idleTimer = nil
        if case .done = state { cleanUp(success: true) } else { cleanUp(success: false) }
        if case .failed(let m) = state {
            NSLog("Bounce: file %@ failed: %@", id, m)
        }
        let channel = self.channel
        if let reply {
            channel.send(reply.encodedLine()) { _ in channel.cancel() }
        } else {
            channel.cancel()
        }
        let bytes = self.bytes
        DispatchQueue.main.async { [self] in onEnd?(self, state, bytes) }
    }
}

/// Phone → Mac: `file_push` header, then exactly `size` bytes into a part file.
final class ReceiveJob: TransferJob {
    private let size: Int64
    private let rawName: String
    private let folder: DownloadFolder
    private let capacity: (URL) -> Int64?
    /// Space promised to other pushes in progress when this one was admitted.
    private let reserved: Int64
    private var part: PartFile?

    init(id: String, channel: FileChannel, size: Int64, rawName: String, folder: DownloadFolder,
         capacity: @escaping (URL) -> Int64?, reserved: Int64, idleTimeout: TimeInterval) {
        self.reserved = reserved
        self.size = size
        self.rawName = rawName
        self.folder = folder
        self.capacity = capacity
        super.init(id: id, channel: channel, idleTimeout: idleTimeout)
    }

    override func begin() {
        do {
            try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        } catch {
            fail("Cannot save file")
            return
        }
        if let free = capacity(folder.url) {
            if free - reserved < size {
                fail("Not enough space")
                return
            }
        } else {
            NSLog("Bounce: free space unknown for %@; accepting %lld bytes", folder.url.path, size)
        }
        let target: URL
        do {
            target = try folder.reserve(rawName)
        } catch {
            fail("Cannot save file")
            return
        }
        do {
            part = try PartFile(finalURL: target)
        } catch {
            unlink(target.path)   // the placeholder
            fail("Cannot save file")
            return
        }
        if size == 0 { complete() } else { read() }
    }

    private func read() {
        channel.receive(max: FileTransferManager.chunkSize) { [weak self] data, isComplete, error in
            guard let self else { return }
            self.queue.async { self.got(data, isComplete, error) }
        }
    }

    private func got(_ data: Data?, _ isComplete: Bool, _ error: Error?) {
        guard !ended, let part else { return }
        if let data, !data.isEmpty {
            touch()
            guard bytes + Int64(data.count) <= size else {
                fail("Received more than \(size) bytes")
                return
            }
            do {
                try part.append(data)
            } catch {
                fail("Cannot write file")
                return
            }
            bytes += Int64(data.count)
            report()
            if bytes == size {
                complete()
                return
            }
        }
        if error != nil {
            fail("Connection lost", reply: false)
        } else if isComplete {
            fail("Incomplete file", reply: false)
        } else {
            read()   // only after the write
        }
    }

    private func complete() {
        guard let part else { return }
        do {
            let url = try part.finish(expected: size)
            guard FileTransferManager.quarantine(url) else {
                unlink(url.path)
                fail("Cannot save file")
                return
            }
            report(force: true)
            finish(.done(url), reply: BounceMessage(type: "file_done", ok: true))
        } catch {
            fail("Cannot save file")
        }
    }

    override func cleanUp(success: Bool) {
        if !success { part?.discard() }
        part = nil
    }
}

/// Mac → phone: `file_data` header, then the file in 256 KiB chunks; waits for the phone's `file_done`.
final class SendJob: TransferJob {
    private let url: URL
    private var handle: FileHandle?
    private var size: Int64 = 0
    /// Bytes handed to `send` (a confirmation may arrive before the last completion).
    private var issued: Int64 = 0
    private var framer = LineFramer(maxLineLength: 64 * 1024)

    init(id: String, channel: FileChannel, url: URL, idleTimeout: TimeInterval) {
        self.url = url
        super.init(id: id, channel: channel, idleTimeout: idleTimeout)
    }

    override func begin() {
        guard let h = try? FileHandle(forReadingFrom: url),
              let end = try? h.seekToEnd(), (try? h.seek(toOffset: 0)) != nil else {
            fail("Cannot read file")
            return
        }
        handle = h
        size = Int64(end)
        let size = self.size, id = self.id
        DispatchQueue.main.async { [weak self] in self?.onSize?(id, size) }
        listen()
        canReply = false
        channel.send(BounceMessage(type: "file_data", size: size).encodedLine()) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                if error != nil { self.fail("Connection lost", reply: false) } else { self.sendNext() }
            }
        }
    }

    /// Sends the next chunk only from the previous send's completion.
    private func sendNext() {
        guard !ended, let handle else { return }
        touch()
        let n = Int(min(Int64(FileTransferManager.chunkSize), size - issued))
        guard n > 0 else { return }   // all sent: wait for file_done
        let data: Data
        do {
            data = try handle.read(upToCount: n) ?? Data()
        } catch {
            fail("Cannot read file")
            return
        }
        guard data.count == n else {
            fail("File changed while sending")
            return
        }
        issued += Int64(n)
        channel.send(data) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.ended else { return }
                if error != nil { self.fail("Connection lost", reply: false); return }
                self.bytes += Int64(n)
                self.report()
                self.sendNext()
            }
        }
    }

    /// Reads the phone's lines while sending, so an early refusal stops the transfer.
    private func listen() {
        channel.receive(max: 64 * 1024) { [weak self] data, isComplete, error in
            guard let self else { return }
            self.queue.async { self.heard(data, isComplete, error) }
        }
    }

    private func heard(_ data: Data?, _ isComplete: Bool, _ error: Error?) {
        guard !ended else { return }
        if let data, !data.isEmpty {
            touch()
            for line in framer.append(data) {
                guard let m = try? JSONDecoder().decode(BounceMessage.self, from: Data(line.utf8)),
                      m.type == "file_done" else { continue }
                if m.ok == true {
                    if issued == size {
                        bytes = size
                        report(force: true)
                        finish(.done(nil), reply: nil)
                    } else {
                        fail("Phone confirmed before the end", reply: false)
                    }
                } else {
                    fail(m.message ?? "Phone refused the file", reply: false)
                }
                return
            }
            if framer.overflowed { fail("Bad reply from phone", reply: false); return }
        }
        if error != nil || isComplete {
            fail(issued == size ? "Phone did not confirm" : "Connection lost", reply: false)
        } else {
            listen()
        }
    }

    override func cleanUp(success: Bool) {
        try? handle?.close()
        handle = nil
    }
}
