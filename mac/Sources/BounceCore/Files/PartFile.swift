import Foundation

/// Writes an incoming file to a hidden part file beside the final file
/// (`.<final name>.<8 hex>.part`, mode 0600), then atomically renames it over
/// the placeholder made by `DownloadFolder.reserve` (mode becomes 0644).
/// The part name can never equal a sanitized final name (those never start
/// with a dot) and is opened with O_EXCL|O_NOFOLLOW, so it never clobbers or
/// follows anything pre-existing. If a PartFile is deallocated without
/// `finish` or `discard`, it cleans up after itself, but callers should still
/// call `discard` explicitly.
public final class PartFile {
    public enum Error: Swift.Error, Equatable { case sizeMismatch, openFailed(Int32), alreadyFinished }

    public private(set) var written: Int64 = 0
    private let finalURL: URL
    private let partURL: URL
    private var handle: FileHandle?
    private var done = false

    public convenience init(finalURL: URL) throws {
        try self.init(finalURL: finalURL, suffix: {
            String(format: "%08x", UInt32.random(in: .min ... .max))
        })
    }

    /// Test seam: `suffix` supplies the random hex part of the name.
    init(finalURL: URL, suffix: () -> String) throws {
        self.finalURL = finalURL
        let dir = finalURL.deletingLastPathComponent()
        var opened: (URL, Int32)?
        for _ in 0..<16 {
            let url = dir.appendingPathComponent(".\(finalURL.lastPathComponent).\(suffix()).part")
            let fd = open(url.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
            if fd >= 0 { opened = (url, fd); break }
            if errno != EEXIST { throw Error.openFailed(errno) }
        }
        guard let (url, fd) = opened else { throw Error.openFailed(EEXIST) }
        partURL = url
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    deinit {
        if !done {
            try? handle?.close()
            removeAll()
        }
    }

    public func append(_ d: Data) throws {
        guard !done, let handle else { throw Error.alreadyFinished }
        try handle.write(contentsOf: d)
        written += Int64(d.count)
    }

    /// Verifies the size, fsyncs, then renames the part file over the final file.
    /// On any failure removes the part file and the placeholder.
    public func finish(expected: Int64) throws -> URL {
        guard !done, let h = handle else { throw Error.alreadyFinished }
        done = true
        handle = nil
        guard written == expected else {
            try? h.close()
            removeAll()
            throw Error.sizeMismatch
        }
        do {
            fchmod(h.fileDescriptor, 0o644)
            try h.synchronize()
            try h.close()
        } catch {
            removeAll()
            throw error
        }
        if rename(partURL.path, finalURL.path) != 0 {
            let e = errno
            removeAll()
            throw Error.openFailed(e)
        }
        return finalURL
    }

    /// Closes and deletes the part file and the placeholder. No-op after
    /// `finish` or a previous `discard`.
    public func discard() {
        guard !done else { return }
        done = true
        try? handle?.close()
        handle = nil
        removeAll()
    }

    private func removeAll() {
        unlink(partURL.path)
        unlink(finalURL.path)
    }
}
