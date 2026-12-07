import Darwin
import Foundation

/// The app's own settings (S1). Only the claude path so far.
public struct AppSettings: Sendable, Hashable {
    /// Absolute path to the claude executable; nil = search automatically.
    public var claudePath: String?

    public init(claudePath: String? = nil) {
        self.claudePath = claudePath
    }
}

/// Reads and writes `app-settings.json` in the storage root (S1). Same file rules as `project-trust.json`.
public enum AppSettingsFile {
    public static let fileName = "app-settings.json"
    public static let formatVersion = 1

    public enum LoadResult: Sendable, Hashable {
        case missing
        case loaded(AppSettings)
        /// A symlink, an unreadable or undecodable file, or another format version.
        case unreadable
    }

    private struct Stored: Codable {
        var formatVersion: Int
        var claudePath: String?
    }

    public static func load(root: URL) -> LoadResult {
        let path = root.path(percentEncoded: false) + "/" + fileName
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            return errno == ENOENT ? .missing : .unreadable
        }
        defer { Darwin.close(descriptor) }
        guard let bytes = try? SessionLogReader.readAll(descriptor),
              let stored = try? JSONDecoder().decode(Stored.self, from: bytes),
              stored.formatVersion == formatVersion else {
            return .unreadable
        }
        return .loaded(AppSettings(claudePath: stored.claudePath))
    }

    /// Replaces the file atomically (0600, temporary file, `rename(2)`).
    public static func save(_ settings: AppSettings, root: URL) throws(StorageError) {
        let bytes: Data
        do {
            bytes = try PersistenceCoding.makeEncoder().encode(
                Stored(formatVersion: formatVersion, claudePath: settings.claudePath)
            )
        } catch {
            throw .encodingFailed
        }
        let base = root.path(percentEncoded: false)
        let temporary = base + "/.\(fileName).\(UUID().uuidString).tmp"
        var renamed = false
        defer {
            if !renamed {
                unlink(temporary)
            }
        }
        try MetadataFile.writeNew(bytes, to: temporary)
        guard rename(temporary, base + "/" + fileName) == 0 else {
            throw .systemCallFailed(call: "rename", errno: errno)
        }
        renamed = true
    }

    /// The path a launch uses: a non-empty launch argument wins, then the loaded setting; otherwise nil.
    public static func claudePath(root: URL, launchArgument: String?) -> String? {
        if let launchArgument, !launchArgument.isEmpty {
            return launchArgument
        }
        if case .loaded(let settings) = load(root: root) {
            return settings.claudePath
        }
        return nil
    }
}
