import Darwin
import Foundation

/// Reads and writes `<uuid>.json` (D6). Files are created with mode 0600 and never through a symlink.
public enum MetadataFile {
    /// Writes a unique `<uuid>.json.<random UUID>.tmp` with `O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC` and mode 0600,
    /// then `rename(2)`s it over `<uuid>.json`. On any failure the tmp file is unlinked. A leftover tmp never blocks
    /// a write, because every write uses a new name.
    public static func write(_ metadata: SessionMetadata, in directory: SessionDirectory) throws(StorageError) {
        let bytes: Data
        do {
            bytes = try PersistenceCoding.makeEncoder().encode(metadata)
        } catch {
            throw .encodingFailed
        }
        let target = directory.metadataURL(for: metadata.id).path(percentEncoded: false)
        let temporary = directory.sessionsURL.path(percentEncoded: false)
            + "/\(metadata.id.description).json.\(UUID().uuidString).tmp"

        var renamed = false
        defer {
            if !renamed {
                unlink(temporary)
            }
        }
        try writeNew(bytes, to: temporary)
        guard rename(temporary, target) == 0 else {
            throw .systemCallFailed(call: "rename", errno: errno)
        }
        renamed = true
    }

    /// Reads and decodes `<uuid>.json`. Opened with `O_RDONLY|O_NOFOLLOW|O_CLOEXEC`; a symlink is refused.
    /// - Throws: `.symlinkRefused`, `.systemCallFailed`, or `.encodingFailed` if the content does not decode.
    public static func read(_ id: SessionID, in directory: SessionDirectory) throws(StorageError) -> SessionMetadata {
        let path = directory.metadataURL(for: id).path(percentEncoded: false)
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ELOOP {
                throw .symlinkRefused(path: path)
            }
            throw .systemCallFailed(call: "open", errno: code)
        }
        defer { Darwin.close(descriptor) }
        let bytes = try SessionLogReader.readAll(descriptor)
        do {
            return try PersistenceCoding.makeDecoder().decode(SessionMetadata.self, from: bytes)
        } catch {
            throw .encodingFailed
        }
    }

    /// Creates `path` exclusively with mode 0600, writes all of `bytes`, and syncs it.
    private static func writeNew(_ bytes: Data, to path: String) throws(StorageError) {
        let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw .systemCallFailed(call: "open", errno: errno)
        }
        defer { Darwin.close(descriptor) }
        let written = bytes.withUnsafeBytes { buffer -> Int in
            let count = Darwin.write(descriptor, buffer.baseAddress, buffer.count)
            return count >= 0 ? count : -Int(errno)
        }
        if written < 0 {
            throw .systemCallFailed(call: "write", errno: Int32(-written))
        }
        if written != bytes.count {
            throw .shortWrite(expected: bytes.count, written: written)
        }
        guard fsync(descriptor) == 0 else {
            throw .systemCallFailed(call: "fsync", errno: errno)
        }
    }
}
