import Darwin
import Foundation

/// Reads and writes `project-trust.json` in the storage root (S8, D16): the approved digest per project path.
public enum ProjectTrustFile {
    public static let fileName = "project-trust.json"

    /// The stored trust. A missing file is an empty trust; a file that cannot be read or decoded throws, so that the
    /// user is asked again instead of trusting silently.
    /// - Throws: `StorageError.unreadableFile` or `.symlinkRefused`.
    public static func load(root: URL) throws(StorageError) -> ProjectTrust {
        let path = root.path(percentEncoded: false) + "/" + fileName
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return ProjectTrust() }
            if errno == ELOOP { throw .symlinkRefused(path: path) }
            throw .unreadableFile(path: path)
        }
        defer { Darwin.close(descriptor) }
        let bytes = try SessionLogReader.readAll(descriptor)
        guard let trust = try? JSONDecoder().decode(ProjectTrust.self, from: bytes) else {
            throw .unreadableFile(path: path)
        }
        return trust
    }

    /// Replaces the stored trust atomically (0600, temporary file, `rename(2)`).
    public static func save(_ trust: ProjectTrust, root: URL) throws(StorageError) {
        let bytes: Data
        do {
            bytes = try PersistenceCoding.makeEncoder().encode(trust)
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
}
