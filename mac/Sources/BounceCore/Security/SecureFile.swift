import Foundation

/// Private on-disk storage helpers: directories 0700, files 0600, atomic replace.
enum SecureFile {
    struct POSIXFailure: Error, CustomStringConvertible {
        let op: String, path: String, code: Int32
        var description: String { "\(op) \(path): \(String(cString: strerror(code)))" }
    }

    /// Creates `dir` (and parents) if needed and forces it to 0700.
    static func ensureDirectory(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard chmod(dir.path, 0o700) == 0 else { throw POSIXFailure(op: "chmod", path: dir.path, code: errno) }
    }

    /// Writes `data` to a fresh 0600 temp file next to `url`, then renames it over `url`.
    static func write(_ data: Data, to url: URL) throws {
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXFailure(op: "open", path: tmp, code: errno) }
        var ok = fchmod(fd, 0o600) == 0
        var err = ok ? 0 : errno
        if ok {
            ok = data.withUnsafeBytes { buf -> Bool in
                var off = 0
                while off < buf.count {
                    let n = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
                    if n < 0 { if errno == EINTR { continue }; err = errno; return false }
                    off += n
                }
                return true
            }
        }
        if ok, fsync(fd) != 0 { ok = false; err = errno }
        close(fd)
        guard ok else { unlink(tmp); throw POSIXFailure(op: "write", path: tmp, code: err) }
        guard rename(tmp, url.path) == 0 else {
            let e = errno; unlink(tmp)
            throw POSIXFailure(op: "rename", path: url.path, code: e)
        }
    }

    /// Runs `body` while holding an exclusive `flock` on `lockFile` (created 0600).
    /// Serialises the menu app, the CLI and threads within one process.
    static func withExclusiveLock<T>(_ lockFile: URL, _ body: () throws -> T) throws -> T {
        let fd = open(lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXFailure(op: "open", path: lockFile.path, code: errno) }
        defer { close(fd) }   // closing the descriptor releases the lock
        _ = fchmod(fd, 0o600)
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXFailure(op: "flock", path: lockFile.path, code: errno) }
        }
        return try body()
    }
}
