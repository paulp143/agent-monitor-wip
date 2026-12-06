import Darwin
import Foundation

/// Why a project file is not read or not passed on (S8 plan §3). Reason codes only; the App shows the German text.
public enum ProjectFileRefusal: Error, Sendable, Hashable {
    /// Empty, absolute, or with a `.`, `..` or empty component.
    case invalidPath
    /// Resolves outside the canonical project root, also through a symlink (D10). Also a dangling symlink.
    case outsideProject
    case notFound
    /// A folder, a device, a socket or any other entry that is not a regular file.
    case notRegularFile
    /// Larger than the limit the caller passed.
    case tooLarge
    /// Not valid UTF-8.
    case notUTF8
    /// `open(2)` or `fstat(2)` failed for another reason.
    case unreadable
    /// Matched by a blocklist Read path (`**/.env*`, `**/*.pem`, `**/id_*`), see `ProjectConfig`.
    case blocked
    /// Contains the closing tag of the context element, which would end it early in the prompt.
    case containsMarker
}

/// Reads a text file inside a project, fail closed (S8 plan §3, D10).
public enum ProjectFileReader {
    /// Reads the file at `relative` (relative to the project root) as UTF-8 text.
    ///
    /// The path is checked lexically first, then resolved with `RealpathResolver` against the canonical root, and
    /// the file is opened with `O_NOFOLLOW` on the resolved path. Nothing is read past `limit` bytes.
    /// - Parameters:
    ///   - relative: A path such as `docs/arch.md`. No leading `/`, no `.` or `..` component, no empty component.
    ///   - project: The project whose canonical root bounds the read.
    ///   - limit: The largest accepted size in bytes.
    public static func read(_ relative: String, in project: Project, limit: Int) -> Result<String, ProjectFileRefusal> {
        guard isSafeRelativePath(relative) else { return .failure(.invalidPath) }
        guard let canonical = RealpathResolver().relativePath(project.path + "/" + relative, root: project.path) else {
            return .failure(.outsideProject)
        }
        let path = project.path + "/" + canonical
        // O_NONBLOCK keeps open(2) from waiting on a FIFO without a writer; it is cleared again below.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            return .failure(errno == ENOENT ? .notFound : .unreadable)
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return .failure(.unreadable) }
        guard info.st_mode & S_IFMT == S_IFREG else { return .failure(.notRegularFile) }
        guard info.st_size <= limit else { return .failure(.tooLarge) }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) == 0 else { return .failure(.unreadable) }
        // One byte more than the limit, so a file that grew after `fstat` is still refused.
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data = handle.readData(ofLength: limit + 1)
        guard data.count <= limit else { return .failure(.tooLarge) }
        guard let text = String(data: data, encoding: .utf8) else { return .failure(.notUTF8) }
        return .success(text)
    }

    /// True for a non-empty relative path whose components are all ordinary names.
    static func isSafeRelativePath(_ relative: String) -> Bool {
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\0") else { return false }
        return relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { component in
            !component.isEmpty && component != "." && component != ".."
        }
    }
}
