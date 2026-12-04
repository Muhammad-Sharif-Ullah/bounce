import Foundation
import Network

/// A trusted TLS connection whose first line was a `file_push` / `file_fetch` header.
/// `BounceServer` stops line framing and hands it over through `onFileConnection`; from then on
/// the new owner reads and writes `connection` directly and must cancel it when done.
/// Transfer logic is added in Task 10.
public final class FileConnection {
    public let peer: Peer
    /// The decoded header line.
    public let header: BounceMessage
    /// Live connection, already started on the server's queue. Its state handler is cleared.
    public let connection: NWConnection
    /// Bytes that arrived after the header line in the same read. They come before anything
    /// read from `connection` and must be consumed first.
    public let initialData: Data

    init(peer: Peer, header: BounceMessage, connection: NWConnection, initialData: Data) {
        self.peer = peer
        self.header = header
        self.connection = connection
        self.initialData = initialData
    }

    public func cancel() {
        connection.cancel()
    }
}
