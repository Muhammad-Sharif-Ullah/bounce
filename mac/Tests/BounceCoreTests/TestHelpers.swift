import Foundation

func posixPermissions(_ url: URL) throws -> Int {
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attrs[.posixPermissions] as! NSNumber).intValue & 0o777
}

func makeTempDir() throws -> URL {
    let u = FileManager.default.temporaryDirectory
        .appendingPathComponent("bounce-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
