import Foundation

/// Error of the session storage (D6, `docs/spec/storage.md`). Paths are logged only in the error, never in the UI.
public enum StorageError: Error, Sendable, Hashable {
    case symlinkRefused(path: String), notADirectory(path: String), foreignOwner(path: String)
    /// Another app instance holds the lock of the storage root.
    case alreadyInUse
    case systemCallFailed(call: String, errno: Int32)
    case shortWrite(expected: Int, written: Int)
    case encodingFailed, invalidFileName(String)
}
