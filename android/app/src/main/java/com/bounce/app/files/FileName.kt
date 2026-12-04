package com.bounce.app.files

/**
 * Safe naming for received files. Must stay identical to the Mac `FileName`
 * (same vectors in both test suites). Lengths count Unicode code points.
 */
object FileName {
    private const val MAX_LENGTH = 120
    private const val MAX_EXTENSION = 20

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
        if (s.size > MAX_LENGTH) {
            val dot = s.lastIndexOf('.'.code)
            s = if (dot >= 0 && s.size - dot - 1 <= MAX_EXTENSION) {
                val ext = s.subList(dot, s.size)
                s.subList(0, dot).take(MAX_LENGTH - ext.size) + ext
            } else {
                s.take(MAX_LENGTH)
            }
        }
        return if (s.isEmpty()) "file" else build(s)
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
