import Darwin
import Foundation

/// The prompt file of a session: `launch/<uuid>.md` in the storage root (S8, D16). Mode 0600 in a 0700 folder, written
/// to a unique temporary name with `O_EXCL|O_NOFOLLOW` and renamed into place.
public enum LaunchPromptFile {
    /// Writes `text` as the prompt file of `id` and returns its path.
    public static func write(_ text: String, for id: SessionID, in directory: SessionDirectory) throws(StorageError) -> String {
        let target = directory.promptFileURL(for: id).path(percentEncoded: false)
        let temporary = directory.launchURL.path(percentEncoded: false) + "/.\(id.description).\(UUID().uuidString).tmp"
        var renamed = false
        defer {
            if !renamed {
                unlink(temporary)
            }
        }
        try MetadataFile.writeNew(Data(text.utf8), to: temporary)
        guard rename(temporary, target) == 0 else {
            throw .systemCallFailed(call: "rename", errno: errno)
        }
        renamed = true
        return target
    }

    /// Removes the prompt file of `id`. A missing file is not an error.
    public static func remove(for id: SessionID, in directory: SessionDirectory) throws(StorageError) {
        let path = directory.promptFileURL(for: id).path(percentEncoded: false)
        guard unlink(path) == 0 || errno == ENOENT else {
            throw .systemCallFailed(call: "unlink", errno: errno)
        }
    }
}
