import Foundation

/// Safe naming for received files. Must stay byte-for-byte identical to the
/// Android `FileName` (same vectors in both test suites).
public enum FileName {
    static let maxLength = 120
    static let maxExtension = 20

    /// Fixed whitespace set (not locale/OS dependent) so both platforms agree.
    private static func isSpace(_ v: UInt32) -> Bool {
        switch v {
        case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A,
             0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }

    public static func sanitize(_ raw: String) -> String {
        var s = Array(raw.unicodeScalars)
        if let i = s.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            s = Array(s[(i + 1)...])
        }
        s = s.filter { $0.value >= 0x20 && $0.value != 0x7F && $0 != ":" }
        while let f = s.first, isSpace(f.value) { s.removeFirst() }
        while let l = s.last, isSpace(l.value) { s.removeLast() }
        while s.first == "." { s.removeFirst() }
        if s.count > maxLength {
            if let dot = s.lastIndex(of: "."), s.count - dot - 1 <= maxExtension {
                let ext = Array(s[dot...])
                s = Array(s[..<dot].prefix(maxLength - ext.count)) + ext
            } else {
                s = Array(s.prefix(maxLength))
            }
        }
        if s.isEmpty { return "file" }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: s)
        return String(out)
    }

    /// "photo.jpg", 1 -> "photo (1).jpg"; "archive.tar.gz" -> "archive.tar (1).gz".
    public static func numbered(_ name: String, _ n: Int) -> String {
        let s = Array(name.unicodeScalars)
        var out = String.UnicodeScalarView()
        if let dot = s.lastIndex(of: "."), dot > 0 {
            out.append(contentsOf: s[..<dot])
            out.append(contentsOf: " (\(n))".unicodeScalars)
            out.append(contentsOf: s[dot...])
        } else {
            out.append(contentsOf: s)
            out.append(contentsOf: " (\(n))".unicodeScalars)
        }
        return String(out)
    }

    /// `name` if free, else `numbered(name, n)` for the smallest free n >= 1.
    public static func nextFree(_ name: String, taken: Set<String>) -> String {
        if !taken.contains(name) { return name }
        var n = 1
        while taken.contains(numbered(name, n)) { n += 1 }
        return numbered(name, n)
    }
}
