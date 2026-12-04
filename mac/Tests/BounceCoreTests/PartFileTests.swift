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
        XCTAssertEqual(names().count, 2)
        XCTAssertTrue(names().contains("a.bin"))
        XCTAssertTrue(names().contains { $0.hasPrefix(".a.bin.") && $0.hasSuffix(".part") })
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

    func testFinishThenDiscardKeepsDeliveredFile() throws {
        let final = try DownloadFolder(url: root).reserve("k.bin")
        let p = try PartFile(finalURL: final)
        try p.append(Data([9]))
        _ = try p.finish(expected: 1)
        p.discard()
        XCTAssertEqual(try Data(contentsOf: final), Data([9]))
        XCTAssertThrowsError(try p.finish(expected: 1)) {
            XCTAssertEqual($0 as? PartFile.Error, .alreadyFinished)
        }
        XCTAssertEqual(try Data(contentsOf: final), Data([9]))
    }

    func testPartNameCollisionsDoNotClobber() throws {
        let folder = DownloadFolder(url: root)
        let a = try folder.reserve("x.part")
        let b = try folder.reserve("x")
        let pa = try PartFile(finalURL: a)
        let pb = try PartFile(finalURL: b)
        try pa.append(Data("A".utf8))
        try pb.append(Data("B".utf8))
        _ = try pa.finish(expected: 1)
        _ = try pb.finish(expected: 1)
        XCTAssertEqual(try String(contentsOf: a), "A")
        XCTAssertEqual(try String(contentsOf: b), "B")
    }

    func testExistingFileAndSymlinkAtPartPathAreNotTouched() throws {
        let final = try DownloadFolder(url: root).reserve("v.bin")
        let victim = root.appendingPathComponent("victim.txt")
        try Data("precious".utf8).write(to: victim)
        let planted = root.appendingPathComponent(".v.bin.aaaaaaaa.part")
        try FileManager.default.createSymbolicLink(at: planted, withDestinationURL: victim)
        let existing = root.appendingPathComponent(".v.bin.bbbbbbbb.part")
        try Data("mine".utf8).write(to: existing)
        var seq = ["aaaaaaaa", "bbbbbbbb", "cccccccc"].makeIterator()
        let p = try PartFile(finalURL: final, suffix: { seq.next()! })
        try p.append(Data("new".utf8))
        _ = try p.finish(expected: 3)
        XCTAssertEqual(try String(contentsOf: victim), "precious")
        XCTAssertEqual(try String(contentsOf: existing), "mine")
        XCTAssertEqual(try String(contentsOf: final), "new")
    }

    func testDeinitWithoutFinishCleansUp() throws {
        let final = try DownloadFolder(url: root).reserve("z.bin")
        var p: PartFile? = try PartFile(finalURL: final)
        try p?.append(Data(count: 2))
        p = nil
        XCTAssertEqual(names(), [])
    }

    func testReserveLongEmojiNameSucceeds() throws {
        let u = try DownloadFolder(url: root).reserve(String(repeating: "😀", count: 300) + ".pdf")
        XCTAssertLessThanOrEqual(u.lastPathComponent.utf8.count, 200)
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
