import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

/// Helpers for the storage tests. Every test makes its own `amw-<UUID>` folder and removes it with `defer`.
enum StorageTestSupport {
    /// A new, empty folder `amw-<UUID>` in the system temporary folder.
    static func makeScratchFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "amw-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The permission bits (`st_mode & 0o777`) of `path`, without following a symlink.
    static func permissions(of path: String) throws -> Int {
        var info = stat()
        try #require(lstat(path, &info) == 0)
        return Int(info.st_mode & 0o777)
    }

    /// Removes a scratch folder. Cleanup only: a failure here must not hide the test result.
    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
