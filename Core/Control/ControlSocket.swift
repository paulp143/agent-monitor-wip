import Darwin
import Foundation

/// Failures of the control socket. The client and the server map them to `ControlErrorCode`.
public enum ControlSocketError: Error, Sendable, Hashable {
    case pathTooLong(Int)
    case pathOccupied
    case notASocket
    case foreignOwner
    case notFound
    case refused
    case tooLarge
    case timedOut
    case closed
    case systemCallFailed(String, Int32)
}

/// The peer of a connection. `pid` is nil when the kernel does not report it.
public struct ControlPeer: Sendable, Hashable {
    public let uid: uid_t
    public let pid: pid_t?
    /// The process tree of `pid`, read when the connection is accepted, while the peer is still alive (R11). nil when
    /// the server did not read it; the service then reads it itself.
    public let ancestry: [pid_t]?

    public init(uid: uid_t, pid: pid_t?, ancestry: [pid_t]? = nil) {
        self.uid = uid
        self.pid = pid
        self.ancestry = ancestry
    }
}

public enum ControlAccess {
    /// Only the uid of the app itself is admitted, so no other account can drive Sylvr (D17, R9).
    public static func admits(_ peer: ControlPeer, ownUID: uid_t = getuid()) -> Bool {
        peer.uid == ownUID
    }
}

public enum ControlPaths {
    /// `<dataRoot>/control.sock`.
    public static func socketURL(dataRoot: URL) -> URL {
        dataRoot.appending(path: "control.sock")
    }
}

/// POSIX helpers for the control socket. Every descriptor is close-on-exec, every socket is non-blocking and every
/// read or write has a deadline, so no connection can hold a thread forever.
enum ControlSocket {
    /// `sun_path` holds 104 bytes including the terminating zero.
    static let maxPathBytes = 103

    static func address(for path: String) throws(ControlSocketError) -> sockaddr_un {
        let bytes = Array(path.utf8)
        guard bytes.count <= maxPathBytes else { throw .pathTooLong(bytes.count) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        return address
    }

    /// Binds a listening socket at `path`. A stale socket file is replaced; any other file is refused and kept.
    /// Callers hold the app lock, so no other instance can be bound to the same path.
    static func bindListening(at path: String, backlog: Int32 = 16) throws(ControlSocketError)
        -> (fd: Int32, dev: dev_t, ino: ino_t) {
        var socketAddress = try address(for: path)
        try removeStaleSocket(at: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .systemCallFailed("socket", errno) }
        configure(fd)
        let bound = withUnsafePointer(to: &socketAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw .systemCallFailed("bind", code)
        }
        // The folder is 0700, so the window between bind and chmod is not reachable by other accounts.
        guard chmod(path, 0o600) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw .systemCallFailed("chmod", code)
        }
        guard listen(fd, backlog) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw .systemCallFailed("listen", code)
        }
        setNonBlocking(fd)
        var info = stat()
        guard lstat(path, &info) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw .systemCallFailed("lstat", code)
        }
        return (fd, info.st_dev, info.st_ino)
    }

    /// Connects to the socket at `path` and checks that it is a socket of our own uid, on both sides.
    static func connect(to path: String, deadline: ContinuousClock.Instant) throws(ControlSocketError) -> Int32 {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { throw .notFound }
            throw .systemCallFailed("lstat", errno)
        }
        try checkSocketFile(mode: info.st_mode, owner: info.st_uid)
        var socketAddress = try address(for: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .systemCallFailed("socket", errno) }
        configure(fd)
        setNonBlocking(fd)
        while true {
            let result = withUnsafePointer(to: &socketAddress) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if result == 0 { break }
            let code = errno
            if code == EINTR { continue }
            // A full backlog gives EAGAIN on a non-blocking Unix socket: wait for room until the deadline.
            if code == EAGAIN {
                do {
                    try wait(fd, events: Int16(POLLOUT), until: deadline)
                } catch {
                    close(fd)
                    throw error
                }
                continue
            }
            close(fd)
            if code == ECONNREFUSED || code == ENOENT { throw .refused }
            throw .systemCallFailed("connect", code)
        }
        guard let server = peer(of: fd), ControlAccess.admits(server) else {
            close(fd)
            throw .foreignOwner
        }
        return fd
    }

    /// Checks a file found by `lstat`: it must be a socket, owned by `ownUID`. Pure, so the foreign-owner branch can be
    /// tested without another account.
    static func checkSocketFile(mode: mode_t, owner: uid_t, ownUID: uid_t = getuid()) throws(ControlSocketError) {
        guard (mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK) else { throw .notASocket }
        guard owner == ownUID else { throw .foreignOwner }
    }

    /// The uid and pid of the other end of a connected Unix socket. nil when the kernel does not answer.
    static func peer(of fd: Int32) -> ControlPeer? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        let pidKnown = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 && pid > 0
        return ControlPeer(uid: uid, pid: pidKnown ? pid : nil)
    }

    /// Reads up to the first newline, which is not returned. A line longer than `limit` is `tooLarge`.
    static func readLine(_ fd: Int32, limit: Int, deadline: ContinuousClock.Instant) throws(ControlSocketError) -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        // Only the bytes that arrived since the last look are searched, so a long line costs linear time.
        var searched = 0
        while true {
            if let newline = data[searched...].firstIndex(of: 0x0A) {
                guard newline <= limit else { throw .tooLarge }
                return Data(data[data.startIndex..<newline])
            }
            searched = data.count
            guard data.count <= limit else { throw .tooLarge }
            try wait(fd, events: Int16(POLLIN), until: deadline)
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count == 0 { throw .closed }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw .systemCallFailed("read", errno)
            }
            data.append(contentsOf: chunk[0..<count])
        }
    }

    /// Writes all of `data` before the deadline.
    static func writeAll(_ fd: Int32, _ data: Data, deadline: ContinuousClock.Instant) throws(ControlSocketError) {
        let bytes = [UInt8](data)
        var sent = 0
        while sent < bytes.count {
            try wait(fd, events: Int16(POLLOUT), until: deadline)
            let count = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return write(fd, base.advanced(by: sent), bytes.count - sent)
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw .systemCallFailed("write", errno)
            }
            sent += count
        }
    }

    // MARK: - Private helpers

    /// Removes a socket file left by a crash. A file of another kind is refused and kept.
    private static func removeStaleSocket(at path: String) throws(ControlSocketError) {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return }
            throw .systemCallFailed("lstat", errno)
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK) else { throw .pathOccupied }
        guard unlink(path) == 0 else { throw .systemCallFailed("unlink", errno) }
    }

    /// Close-on-exec and no SIGPIPE: a closed peer must not signal the app.
    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }

    /// Waits until `fd` is ready for `events` or the deadline has passed.
    private static func wait(_ fd: Int32, events: Int16, until deadline: ContinuousClock.Instant) throws(ControlSocketError) {
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw .timedOut }
            let milliseconds = remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, Int32(clamping: max(1, milliseconds)))
            if result > 0 { return }
            if result == 0 { continue }
            if errno == EINTR { continue }
            throw .systemCallFailed("poll", errno)
        }
    }
}
