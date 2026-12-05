import Foundation
import Network

/// A trusted TLS connection whose first line was a `file_push` / `file_fetch` header.
/// `BounceServer` stops line framing and hands it over through `onFileConnection`; from then on
/// the new owner reads and writes through `receive` / `send` and must `cancel` it when done.
public final class FileConnection {
    public let peer: Peer
    /// The decoded header line.
    public let header: BounceMessage
    /// Live connection, already started on the server's queue. Its state handler is cleared.
    public let connection: NWConnection
    /// Bytes that arrived after the header line in the same read. `receive` yields them first.
    public let initialData: Data

    private let lock = NSLock()
    private var pending: Data

    init(peer: Peer, header: BounceMessage, connection: NWConnection, initialData: Data) {
        self.peer = peer
        self.header = header
        self.connection = connection
        self.initialData = initialData
        self.pending = initialData
    }

    /// Delivers up to `max` bytes: first what is left of `initialData`, then from the connection.
    /// `isComplete` marks the end of the stream. Keep at most one receive outstanding.
    public func receive(max: Int, _ cb: @escaping (Data?, Bool, Error?) -> Void) {
        lock.lock()
        if !pending.isEmpty {
            let n = min(max, pending.count)
            let chunk = pending.prefix(n)
            pending = Data(pending.dropFirst(n))
            lock.unlock()
            cb(Data(chunk), false, nil)
            return
        }
        lock.unlock()
        connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, isComplete, error in
            cb(data, isComplete, error)
        }
    }

    /// `done` runs once the stack has taken the bytes (or with the error).
    public func send(_ d: Data, done: @escaping (Error?) -> Void) {
        connection.send(content: d, completion: .contentProcessed { done($0) })
    }

    public func cancel() {
        connection.cancel()
    }
}
