import Foundation

/// A project is the working directory of an agent (D4).
///
/// Two projects are equal if their canonical paths are equal (D10).
/// The display name is the folder name.
public struct Project: Hashable, Identifiable, Sendable {
    /// Canonical absolute path of the working directory, without a trailing slash (except `/`).
    ///
    /// If the folder exists, this is the physical path from `realpath(3)`: symlinks are resolved,
    /// `/tmp/x` becomes `/private/tmp/x`. Claude Code and agy report their working directory the same way.
    /// If it does not exist, the path is only normalized lexically (`.`/`..` resolved).
    public let path: String

    /// Creates a project from the URL of the working directory and determines the canonical path (D10).
    ///
    /// `URL.resolvingSymlinksInPath()` is deliberately not used: on macOS it strips the `/private`
    /// prefix and would turn `/private/tmp/x` into `/tmp/x`, which is not the physical path.
    /// - Parameter directory: File URL of the working directory. Any other URL is a programmer
    ///   error (the folder always comes from a file picker or from a path).
    public init(directory: URL) {
        precondition(directory.isFileURL, "Project needs a file URL, not \(directory.absoluteString)")
        let lexical = Self.stripTrailingSlashes(directory.standardizedFileURL.path(percentEncoded: false))
        self.path = Self.physicalPath(of: lexical) ?? lexical
    }

    /// Stable identity of the project: the canonical path.
    public var id: String { path }

    /// File URL of the working directory.
    public var directory: URL { URL(filePath: path, directoryHint: .isDirectory) }

    /// Display name: the last path component (folder name).
    public var displayName: String { directory.lastPathComponent }

    /// Physical path via `realpath(3)`, `nil` if the path does not exist or cannot be resolved.
    private static func physicalPath(of path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return stripTrailingSlashes(String(cString: resolved))
    }

    private static func stripTrailingSlashes(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }
}

/// Only the path is stored, as a single string (D6).
/// Decoding does not normalize it again (D10); it only checks that the path is absolute and lexically normalized.
extension Project: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let stored = try container.decode(String.self)
        guard stored.hasPrefix("/") else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Project path must be absolute: \(stored)"
            )
        }
        guard !Self.isLexicallyUnnormalized(stored) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Project path is not normalized: \(stored)"
            )
        }
        self.path = stored
    }

    /// True if `init(directory:)` could never produce this path: a trailing slash (except `/`),
    /// an empty component, or a `.` or `..` component.
    private static func isLexicallyUnnormalized(_ path: String) -> Bool {
        if path.count > 1, path.hasSuffix("/") { return true }
        if path.contains("//") || path.contains("/./") || path.contains("/../") { return true }
        return path.hasSuffix("/.") || path.hasSuffix("/..")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(path)
    }
}
