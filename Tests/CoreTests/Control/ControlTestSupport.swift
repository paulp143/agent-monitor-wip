import Foundation

/// Helpers for the socket tests. A Unix socket path is limited to 103 bytes, so the roots live directly under
/// `/private/tmp` with a UUID name, not in the long temporary folder of the user.
enum ControlTestSupport {
    /// A new folder `/private/tmp/amw-<UUID>` with mode 0700.
    static func makeShortRoot() throws -> URL {
        let url = URL(filePath: "/private/tmp/amw-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
