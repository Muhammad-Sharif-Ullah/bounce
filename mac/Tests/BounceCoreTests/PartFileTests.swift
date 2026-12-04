import XCTest
@testable import BounceCore

final class PartFileTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = try makeTempDir() }
    override func tearDownWithError() throws { if let root { try? FileManager.default.removeItem(at: root) } }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted()
    }

    func testReserveIsUniqueUnderConcurrency() throws {
        let folder = DownloadFolder(url: root)
        let lock = NSLock()
        var urls: [URL] = []
        DispatchQueue.concurrentPerform(iterations: 20) { _ in
            if let u = try? folder.reserve("photo.jpg") { lock.lock(); urls.append(u); lock.unlock() }
        }
        XCTAssertEqual(Set(urls.map { $0.lastPathComponent }).count, 20)
        XCTAssertTrue(names().contains("photo.jpg"))
        XCTAssertTrue(names().contains("photo (1).jpg"))
        XCTAssertEqual(names().count, 20)
    }

    func testReserveSanitizesName() throws {
        let u = try DownloadFolder(url: root).reserve("../../evil.sh")
        XCTAssertEqual(u.deletingLastPathComponent().standardizedFileURL.path, root.standardizedFileURL.path)
        XCTAssertEqual(u.lastPathComponent, "evil.sh")
    }

    func testPartFileHappyPath() throws {
        let final = try DownloadFolder(url: root).reserve("a.bin")
        let p = try PartFile(finalURL: final)
        try p.append(Data([1, 2, 3]))
        try p.append(Data([4, 5]))
        XCTAssertEqual(p.written, 5)
        XCTAssertEqual(names(), ["a.bin", "a.bin.part"])
        let url = try p.finish(expected: 5)
        XCTAssertEqual(url, final)
        XCTAssertEqual(try Data(contentsOf: final), Data([1, 2, 3, 4, 5]))
        XCTAssertEqual(names(), ["a.bin"])
    }

    func testZeroByteFileCompletes() throws {
        let final = try DownloadFolder(url: root).reserve("empty")
        let p = try PartFile(finalURL: final)
        let url = try p.finish(expected: 0)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.size] as? NSNumber)?.int64Value, 0)
        XCTAssertEqual(names(), ["empty"])
    }

    func testPartFileDiscardOnShortStream() throws {
        let final = try DownloadFolder(url: root).reserve("short.bin")
        let p = try PartFile(finalURL: final)
        try p.append(Data(count: 10))
        XCTAssertThrowsError(try p.finish(expected: 20)) {
            XCTAssertEqual($0 as? PartFile.Error, .sizeMismatch)
        }
        XCTAssertEqual(names(), [])
    }

    func testDiscardRemovesEverything() throws {
        let final = try DownloadFolder(url: root).reserve("d.bin")
        let p = try PartFile(finalURL: final)
        try p.append(Data(count: 3))
        p.discard()
        p.discard()
        XCTAssertEqual(names(), [])
    }
}
