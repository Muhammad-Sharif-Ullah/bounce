import Foundation

/// Writes an incoming file to `<final name>.part` (mode 0644) beside the final
/// file, then atomically renames it over the placeholder made by `reserve`.
public final class PartFile {
    public enum Error: Swift.Error, Equatable { case sizeMismatch, openFailed(Int32) }

    public private(set) var written: Int64 = 0
    private let finalURL: URL
    private let partURL: URL
    private var handle: FileHandle?

    public init(finalURL: URL) throws {
        self.finalURL = finalURL
        self.partURL = finalURL.appendingPathExtension("part")
        let fd = open(partURL.path, O_CREAT | O_TRUNC | O_WRONLY, 0o644)
        if fd < 0 { throw Error.openFailed(errno) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    deinit { try? handle?.close() }

    public func append(_ d: Data) throws {
        guard let handle else { throw Error.openFailed(EBADF) }
        try handle.write(contentsOf: d)
        written += Int64(d.count)
    }

    /// Verifies the size, then renames the part file over the final file.
    /// On mismatch (or rename failure) removes the part file and the placeholder.
    public func finish(expected: Int64) throws -> URL {
        try? handle?.close()
        handle = nil
        guard written == expected else {
            removeAll()
            throw Error.sizeMismatch
        }
        if rename(partURL.path, finalURL.path) != 0 {
            let e = errno
            removeAll()
            throw Error.openFailed(e)
        }
        return finalURL
    }

    /// Closes and deletes the part file and the placeholder. Safe to call twice.
    public func discard() {
        try? handle?.close()
        handle = nil
        removeAll()
    }

    private func removeAll() {
        unlink(partURL.path)
        unlink(finalURL.path)
    }
}
