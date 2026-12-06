import Darwin
import Foundation

/// `<root>/sessions/`, mode 0700, locked with flock(LOCK_EX|LOCK_NB) on `<root>/.lock` (0600, O_NOFOLLOW).
///
/// Both the root and `sessions/` are created with mode 0700. A symlink is refused, a foreign owner is refused,
/// and a wider mode is tightened to 0700. The lock fd lives as long as the object, so a second app instance
/// cannot open the same root while this object exists.
public final class SessionDirectory: Sendable {
    /// The root folder, without a trailing slash. The control socket lives here (D17).
    public let rootURL: URL
    public let sessionsURL: URL
    /// The `launch/` folder (0700): the prompt files of the sessions (S8, D16).
    public let launchURL: URL
    /// The descriptor that holds the flock. Closed in `deinit`, which releases the lock.
    private let lockDescriptor: Int32

    private init(rootURL: URL, sessionsURL: URL, launchURL: URL, lockDescriptor: Int32) {
        self.rootURL = rootURL
        self.sessionsURL = sessionsURL
        self.launchURL = launchURL
        self.lockDescriptor = lockDescriptor
    }

    deinit {
        close(lockDescriptor)
    }

    /// Creates or checks the root and `sessions/`, then takes the lock.
    /// - Throws: `.symlinkRefused`, `.notADirectory`, `.foreignOwner`, `.alreadyInUse` or `.systemCallFailed`.
    public static func open(root: URL) throws(StorageError) -> SessionDirectory {
        // A trailing slash would make lstat(2) follow a symlink, so it is removed first.
        var rootPath = root.path(percentEncoded: false)
        while rootPath.count > 1, rootPath.hasSuffix("/") {
            rootPath.removeLast()
        }
        try ensureDirectory(rootPath)
        let sessionsPath = rootPath + "/sessions"
        try ensureDirectory(sessionsPath)
        let launchPath = rootPath + "/launch"
        try ensureDirectory(launchPath)
        let descriptor = try lock(rootPath + "/.lock")
        return SessionDirectory(
            rootURL: URL(filePath: rootPath, directoryHint: .isDirectory),
            sessionsURL: URL(filePath: sessionsPath, directoryHint: .isDirectory),
            launchURL: URL(filePath: launchPath, directoryHint: .isDirectory),
            lockDescriptor: descriptor
        )
    }

    /// The JSONL log of a session: `<uuid>.jsonl`, built from `SessionID.description` only.
    public func logURL(for id: SessionID) -> URL {
        sessionsURL.appending(path: "\(id.description).jsonl")
    }

    /// The prompt file of a session: `launch/<uuid>.md` (D16).
    public func promptFileURL(for id: SessionID) -> URL {
        launchURL.appending(path: "\(id.description).md")
    }

    /// The metadata file of a session: `<uuid>.json`.
    public func metadataURL(for id: SessionID) -> URL {
        sessionsURL.appending(path: "\(id.description).json")
    }

    /// The ids of the sessions in the folder. Only names whose part before the first dot parses as a UUID that
    /// round-trips to lowercase are used; names ending in `.tmp` are ignored.
    public func sessionIDs() throws(StorageError) -> [SessionID] {
        let path = sessionsURL.path(percentEncoded: false)
        guard let directory = opendir(path) else {
            throw .systemCallFailed(call: "opendir", errno: errno)
        }
        defer { closedir(directory) }
        var found: Set<String> = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                String(cString: UnsafeRawPointer(pointer).assumingMemoryBound(to: CChar.self))
            }
            guard !name.hasSuffix(".tmp") else { continue }
            let stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            guard let uuid = UUID(uuidString: stem), uuid.uuidString.lowercased() == stem else { continue }
            found.insert(stem)
        }
        return found.sorted().compactMap { UUID(uuidString: $0).map { SessionID(uuid: $0) } }
    }

    /// Removes the files of one session: its metadata, its log and its leftover `<uuid>.json.<uuid>.tmp` files.
    ///
    /// The metadata goes first, so a failure there leaves the session untouched. A missing file counts as removed.
    /// Entries are unlinked relative to a descriptor of `sessions/` opened with `O_NOFOLLOW`, so a symlink is
    /// removed itself and its target is never touched. The folder is synced at the end.
    /// - Returns: the errors of the log, tmp and sync steps. They are not fatal: the metadata is already gone.
    /// - Throws: `.systemCallFailed` only when the metadata cannot be unlinked.
    @discardableResult
    public func removeFiles(for id: SessionID) throws(StorageError) -> [StorageError] {
        let folder = sessionsURL.path(percentEncoded: false)
        let descriptor = Darwin.open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw .systemCallFailed(call: "open", errno: errno)
        }
        defer { close(descriptor) }

        let metadataName = "\(id.description).json"
        if let error = Self.unlinkEntry(metadataName, in: descriptor) {
            throw error
        }
        var failures: [StorageError] = []
        if let error = Self.unlinkEntry("\(id.description).jsonl", in: descriptor) {
            failures.append(error)
        }
        let tmpPrefix = "\(metadataName)."
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder)
            for name in names where name.hasPrefix(tmpPrefix) && name.hasSuffix(".tmp") {
                if let error = Self.unlinkEntry(name, in: descriptor) {
                    failures.append(error)
                }
            }
        } catch {
            failures.append(.systemCallFailed(call: "readdir", errno: EIO))
        }
        if fsync(descriptor) != 0 {
            failures.append(.systemCallFailed(call: "fsync", errno: errno))
        }
        return failures
    }

    /// Removes leftovers of interrupted writes: `<uuid>.json.<uuid>.tmp` files, and `<uuid>.jsonl` logs without a
    /// `<uuid>.json`. Only exact UUID-derived names are touched, and only if they are older than `maxAge` (OPEN-4).
    /// A log whose metadata exists is kept, even if the metadata cannot be decoded.
    /// - Returns: the number of entries removed.
    /// - Throws: `.systemCallFailed` if the folder cannot be listed or opened.
    @discardableResult
    public func sweepLeftovers(now: Date = Date(), maxAge: TimeInterval = 3600) throws(StorageError) -> Int {
        let folder = sessionsURL.path(percentEncoded: false)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder)
        } catch {
            throw .systemCallFailed(call: "readdir", errno: EIO)
        }
        let descriptor = Darwin.open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw .systemCallFailed(call: "open", errno: errno)
        }
        defer { close(descriptor) }

        let existing = Set(names)
        var removed = 0
        for name in names where Self.isLeftover(name, existing: existing) {
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            guard now.timeIntervalSince(modified) > maxAge else { continue }
            if unlinkat(descriptor, name, 0) == 0 {
                removed += 1
            }
        }
        return removed
    }

    // MARK: - Helpers

    /// `true` for `<uuid>.json.<uuid>.tmp` (the random part may be in any case, as `MetadataFile` writes it) and for `<uuid>.jsonl` without a `<uuid>.json` in `existing`.
    static func isLeftover(_ name: String, existing: Set<String>) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if name.hasSuffix(".tmp") {
            return parts.count == 4 && parts[1] == "json" && parts[3] == "tmp"
                && isCanonicalUUID(parts[0]) && UUID(uuidString: parts[2]) != nil
        }
        if name.hasSuffix(".jsonl") {
            return parts.count == 2 && isCanonicalUUID(parts[0]) && !existing.contains("\(parts[0]).json")
        }
        return false
    }

    /// A UUID in the lowercase form that `SessionID.description` uses.
    private static func isCanonicalUUID(_ text: String) -> Bool {
        UUID(uuidString: text)?.uuidString.lowercased() == text
    }

    /// Unlinks `name` in the folder behind `descriptor`. A missing entry is not an error.
    private static func unlinkEntry(_ name: String, in descriptor: Int32) -> StorageError? {
        guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else {
            return .systemCallFailed(call: "unlinkat", errno: errno)
        }
        return nil
    }

    /// Creates the folder with mode 0700 if it is missing, then checks that it is a real folder of this user.
    static func ensureDirectory(_ path: String) throws(StorageError) {
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            throw .systemCallFailed(call: "mkdir", errno: errno)
        }
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw .systemCallFailed(call: "lstat", errno: errno)
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: throw .symlinkRefused(path: path)
        case S_IFDIR: break
        default: throw .notADirectory(path: path)
        }
        guard info.st_uid == geteuid() else {
            throw .foreignOwner(path: path)
        }
        if info.st_mode & 0o777 != 0o700, chmod(path, 0o700) != 0 {
            throw .systemCallFailed(call: "chmod", errno: errno)
        }
    }

    /// Opens or creates the lock file (0600, no symlink) and takes the exclusive, non-blocking flock.
    private static func lock(_ path: String) throws(StorageError) -> Int32 {
        // `Darwin.open`: inside this type `open` names the static `open(root:)`.
        let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw .systemCallFailed(call: "open", errno: errno)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw .systemCallFailed(call: "fstat", errno: code)
        }
        guard info.st_uid == geteuid() else {
            close(descriptor)
            throw .foreignOwner(path: path)
        }
        if info.st_mode & 0o777 != 0o600, fchmod(descriptor, 0o600) != 0 {
            let code = errno
            close(descriptor)
            throw .systemCallFailed(call: "fchmod", errno: code)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK {
                throw .alreadyInUse
            }
            throw .systemCallFailed(call: "flock", errno: code)
        }
        return descriptor
    }
}
