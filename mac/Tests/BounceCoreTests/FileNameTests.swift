import XCTest
@testable import BounceCore

final class FileNameTests: XCTestCase {
    func testSanitizeVectors() {
        XCTAssertEqual(FileName.sanitize("../../etc/passwd"), "passwd")
        XCTAssertEqual(FileName.sanitize("C:\\Users\\x\\evil.exe"), "evil.exe")
        XCTAssertEqual(FileName.sanitize(".bashrc"), "bashrc")
        XCTAssertEqual(FileName.sanitize("a\u{0}b\nc.txt"), "abc.txt")
        XCTAssertEqual(FileName.sanitize(""), "file")
        XCTAssertEqual(FileName.sanitize("..."), "file")
        XCTAssertEqual(FileName.sanitize("photo.jpg"), "photo.jpg")
        XCTAssertEqual(FileName.sanitize("résumé 📄.pdf"), "résumé 📄.pdf")
        XCTAssertEqual(FileName.sanitize("a:b\u{7F}c"), "abc")
        XCTAssertEqual(FileName.sanitize("  x.txt \u{A0}"), "x.txt")
    }

    func testCapKeepsExtension() {
        let out = FileName.sanitize(String(repeating: "a", count: 300) + ".pdf")
        XCTAssertEqual(out.unicodeScalars.count, 120)
        XCTAssertTrue(out.hasSuffix(".pdf"))
    }

    func testCapNeverSplitsSurrogatePair() {
        let out = FileName.sanitize(String(repeating: "📄", count: 200) + ".txt")
        // 4-byte scalars: the 200-byte cap binds before the 120 code point cap.
        XCTAssertEqual(out.unicodeScalars.count, 53)
        XCTAssertEqual(out, String(repeating: "📄", count: 49) + ".txt")
    }

    func testLongExtensionIsJustCapped() {
        let out = FileName.sanitize("a." + String(repeating: "b", count: 300))
        XCTAssertEqual(out.unicodeScalars.count, 120)
        XCTAssertTrue(out.hasPrefix("a.bbb"))
    }

    func testByteCapVectors() {
        XCTAssertEqual(FileName.sanitize(String(repeating: "😀", count: 100) + ".pdf"),
                       String(repeating: "😀", count: 49) + ".pdf")
        XCTAssertEqual(FileName.sanitize(String(repeating: "漢", count: 100) + ".txt"),
                       String(repeating: "漢", count: 65) + ".txt")
    }

    func testTruncatedStemTrimsTrailingSpacesAndDots() {
        let out = FileName.sanitize(String(repeating: "a", count: 115) + " . . " + String(repeating: "b", count: 50) + ".pdf")
        XCTAssertEqual(out, String(repeating: "a", count: 115) + ".pdf")
        XCTAssertEqual(FileName.sanitize(" . "), "file")
    }

    func testNumbered() {
        XCTAssertEqual(FileName.numbered("photo.jpg", 1), "photo (1).jpg")
        XCTAssertEqual(FileName.numbered("README", 2), "README (2)")
        XCTAssertEqual(FileName.numbered("archive.tar.gz", 1), "archive.tar (1).gz")
    }

    func testNextFree() {
        XCTAssertEqual(FileName.nextFree("a.txt", taken: []), "a.txt")
        XCTAssertEqual(FileName.nextFree("a.txt", taken: ["a.txt"]), "a (1).txt")
        XCTAssertEqual(FileName.nextFree("a.txt", taken: ["a.txt", "a (1).txt", "a (3).txt"]), "a (2).txt")
    }

    func testSizeAbove4GBRoundTripsInHeader() throws {
        let m = BounceMessage(type: "file_offer", size: 5_000_000_000)
        let line = m.encodedLine().dropLast()
        let back = try JSONDecoder().decode(BounceMessage.self, from: Data(line))
        XCTAssertEqual(back.size, 5_000_000_000)
    }
}
