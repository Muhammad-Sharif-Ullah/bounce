package com.bounce.app.files

/**
 * Safe naming for received files. Must stay identical to the Mac `FileName`
 * (same vectors in both test suites). Lengths count Unicode code points.
 */
object FileName {
    private const val MAX_LENGTH = 120
    private const val MAX_EXTENSION = 20
    private const val MAX_BYTES = 200

    private fun isSpace(c: Int) = when (c) {
        in 0x09..0x0D, 0x20, 0x85, 0xA0, 0x1680, in 0x2000..0x200A,
        0x2028, 0x2029, 0x202F, 0x205F, 0x3000 -> true
        else -> false
    }

    private fun codePoints(s: String): List<Int> = s.codePoints().toArray().toList()

    private fun build(cps: List<Int>): String {
        val sb = StringBuilder()
        for (c in cps) sb.appendCodePoint(c)
        return sb.toString()
    }

    fun sanitize(raw: String): String {
        var s = codePoints(raw)
        val slash = s.indexOfLast { it == '/'.code || it == '\\'.code }
        if (slash >= 0) s = s.subList(slash + 1, s.size)
        s = s.filter { it >= 0x20 && it != 0x7F && it != ':'.code }
        s = s.dropWhile { isSpace(it) }.dropLastWhile { isSpace(it) }
        s = s.dropWhile { it == '.'.code }
        s = cap(s)
        return if (s.isEmpty()) "file" else build(s)
    }

    private fun utf8Len(c: Int) = if (c < 0x80) 1 else if (c < 0x800) 2 else if (c < 0x10000) 3 else 4

    /**
     * Caps at 120 code points and 200 UTF-8 bytes, keeping a short extension and
     * cutting the stem by whole code points. Only when it truncates, trailing
     * spaces/dots of the stem are trimmed; an emptied stem becomes "file".
     */
    private fun cap(s: List<Int>): List<Int> {
        if (s.size <= MAX_LENGTH && s.sumOf { utf8Len(it) } <= MAX_BYTES) return s
        var stem = s
        var ext = emptyList<Int>()
        val dot = s.lastIndexOf('.'.code)
        if (dot >= 0 && s.size - dot - 1 <= MAX_EXTENSION) {
            stem = s.subList(0, dot)
            ext = s.subList(dot, s.size)
        }
        val extBytes = ext.sumOf { utf8Len(it) }
        var used = 0
        var keep = 0
        for (c in stem) {
            val b = utf8Len(c)
            if (keep + ext.size + 1 > MAX_LENGTH || used + b + extBytes > MAX_BYTES) break
            used += b
            keep++
        }
        var out = stem.take(keep).dropLastWhile { it == ' '.code || it == '.'.code }
        if (out.isEmpty()) out = "file".map { it.code }
        return out + ext
    }

    /** "photo.jpg", 1 -> "photo (1).jpg"; "archive.tar.gz" -> "archive.tar (1).gz". */
    fun numbered(name: String, n: Int): String {
        val dot = name.lastIndexOf('.')
        return if (dot > 0) name.substring(0, dot) + " ($n)" + name.substring(dot)
        else "$name ($n)"
    }

    /** `name` if free, else `numbered(name, n)` for the smallest free n >= 1. */
    fun nextFree(name: String, taken: Set<String>): String {
        if (name !in taken) return name
        var n = 1
        while (numbered(name, n) in taken) n++
        return numbered(name, n)
    }
}
