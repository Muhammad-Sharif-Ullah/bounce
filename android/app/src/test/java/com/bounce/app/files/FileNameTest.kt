package com.bounce.app.files

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class FileNameTest {
    @Test fun sanitizeVectors() {
        assertEquals("passwd", FileName.sanitize("../../etc/passwd"))
        assertEquals("evil.exe", FileName.sanitize("C:\\Users\\x\\evil.exe"))
        assertEquals("bashrc", FileName.sanitize(".bashrc"))
        assertEquals("abc.txt", FileName.sanitize("a\u0000b\nc.txt"))
        assertEquals("file", FileName.sanitize(""))
        assertEquals("file", FileName.sanitize("..."))
        assertEquals("photo.jpg", FileName.sanitize("photo.jpg"))
        assertEquals("résumé 📄.pdf", FileName.sanitize("résumé 📄.pdf"))
        assertEquals("abc", FileName.sanitize("a:b\u007Fc"))
        assertEquals("x.txt", FileName.sanitize("  x.txt \u00A0"))
    }

    @Test fun capKeepsExtension() {
        val out = FileName.sanitize("a".repeat(300) + ".pdf")
        assertEquals(120, out.codePointCount(0, out.length))
        assertTrue(out.endsWith(".pdf"))
    }

    @Test fun capNeverSplitsSurrogatePair() {
        val out = FileName.sanitize("📄".repeat(200) + ".txt")
        // 4-byte code points: the 200-byte cap binds before the 120 code point cap.
        assertEquals(53, out.codePointCount(0, out.length))
        assertEquals("📄".repeat(49) + ".txt", out)
    }

    @Test fun longExtensionIsJustCapped() {
        val out = FileName.sanitize("a." + "b".repeat(300))
        assertEquals(120, out.codePointCount(0, out.length))
        assertTrue(out.startsWith("a.bbb"))
    }

    @Test fun byteCapVectors() {
        assertEquals("😀".repeat(49) + ".pdf", FileName.sanitize("😀".repeat(100) + ".pdf"))
        assertEquals("漢".repeat(65) + ".txt", FileName.sanitize("漢".repeat(100) + ".txt"))
    }

    @Test fun truncatedStemTrimsTrailingSpacesAndDots() {
        val out = FileName.sanitize("a".repeat(115) + " . . " + "b".repeat(50) + ".pdf")
        assertEquals("a".repeat(115) + ".pdf", out)
        assertEquals("file", FileName.sanitize(" . "))
    }

    @Test fun numbered() {
        assertEquals("photo (1).jpg", FileName.numbered("photo.jpg", 1))
        assertEquals("README (2)", FileName.numbered("README", 2))
        assertEquals("archive.tar (1).gz", FileName.numbered("archive.tar.gz", 1))
    }

    @Test fun reserveTwiceGivesDistinctNames() {
        val taken = mutableSetOf<String>()
        val a = FileName.nextFree("photo.jpg", taken); taken += a
        val b = FileName.nextFree("photo.jpg", taken); taken += b
        val c = FileName.nextFree("photo.jpg", taken)
        assertEquals("photo.jpg", a)
        assertEquals("photo (1).jpg", b)
        assertEquals("photo (2).jpg", c)
    }

    @Test fun nextFreeSkipsGaps() {
        assertEquals("a (2).txt", FileName.nextFree("a.txt", setOf("a.txt", "a (1).txt", "a (3).txt")))
    }
}
