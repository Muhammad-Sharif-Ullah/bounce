import Foundation

/// Hands out unique final file names inside the download directory. Each name is
/// claimed by creating an empty placeholder with O_CREAT|O_EXCL, so concurrent
/// transfers (even from other processes) never collide. Lock-free and thread-safe.
public final class DownloadFolder {
    public enum Error: Swift.Error { case noFreeName, nameTooLong, createFailed(Int32) }

    public let url: URL
    static let maxAttempts = 10_000

    public init(url: URL) { self.url = url }

    public func reserve(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let base = FileName.sanitize(name)
        for n in 0..<Self.maxAttempts {
            let candidate = n == 0 ? base : FileName.numbered(base, n)
            let target = url.appendingPathComponent(candidate)
            let fd = open(target.path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
            if fd >= 0 { close(fd); return target }
            if errno == ENAMETOOLONG { throw Error.nameTooLong }
            if errno != EEXIST { throw Error.createFailed(errno) }
        }
        throw Error.noFreeName
    }
}
