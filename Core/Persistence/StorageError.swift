import Foundation

/// Error of the session storage (D6, `docs/spec/storage.md`). Paths are logged only in the error, never in the UI.
public enum StorageError: Error, Sendable, Hashable {
    case symlinkRefused(path: String), notADirectory(path: String), foreignOwner(path: String)
    /// Another app instance holds the lock of the storage root.
    case alreadyInUse
    case systemCallFailed(call: String, errno: Int32)
    case shortWrite(expected: Int, written: Int)
    case encodingFailed, invalidFileName(String)
    /// The session log would grow past its size limit (S6). Nothing was written.
    case logLimitReached(limit: Int)
    /// A rule or blocklist file in the storage root cannot be read or decoded, so it is not replaced (S7).
    case unreadableFile(path: String)
    /// An older log window was asked for at an offset that is not a line start inside the log (#8).
    case invalidLogOffset(Int)
}
