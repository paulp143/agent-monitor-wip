import Darwin
import Foundation

/// Starts a process with `posix_spawn` in its own process group.
///
/// Why not `Foundation.Process`: Process does put the child into its own group (observed, but not
/// documented) and reaps it itself. Killing the whole group without a PID-reuse race requires holding
/// the zombie with `waitid(WNOWAIT)` first, which only works when the host does its own reaping.
enum PosixSpawn {
    struct Spawned {
        let pid: pid_t
        /// Write end of the child's stdin (blocking, no SIGPIPE).
        let stdinWrite: Int32
        /// Read ends of stdout/stderr (non-blocking).
        let stdoutRead: Int32
        let stderrRead: Int32
    }

    static func spawn(_ configuration: ProcessLaunchConfiguration) throws(ProcessLaunchError) -> Spawned {
        let path = configuration.executablePath
        guard path.hasPrefix("/") else { throw .executablePathNotAbsolute(path) }
        guard isExecutableFile(path) else { throw .executableNotFound(path) }
        guard isDirectory(configuration.workingDirectory) else {
            throw .workingDirectoryNotFound(configuration.workingDirectory)
        }
        let argv = [path] + configuration.arguments
        for argument in argv where argument.utf8.contains(0) {
            throw .invalidArgument(argument)
        }
        var envStrings: [String] = []
        for (key, value) in configuration.environment.sorted(by: { $0.key < $1.key }) {
            guard !key.isEmpty, !key.contains("="), !key.utf8.contains(0), !value.utf8.contains(0) else {
                throw .invalidArgument(key)
            }
            envStrings.append(key + "=" + value)
        }

        let stdinPipe = try makePipe()
        let stdoutPipe: (read: Int32, write: Int32)
        let stderrPipe: (read: Int32, write: Int32)
        do {
            stdoutPipe = try makePipe()
        } catch {
            closeAll([stdinPipe.read, stdinPipe.write])
            throw error
        }
        do {
            stderrPipe = try makePipe()
        } catch {
            closeAll([stdinPipe.read, stdinPipe.write, stdoutPipe.read, stdoutPipe.write])
            throw error
        }

        var actions = posix_spawn_file_actions_t(bitPattern: 0)
        var attributes = posix_spawnattr_t(bitPattern: 0)
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, stdinPipe.read, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe.write, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe.write, STDERR_FILENO)
        posix_spawn_file_actions_addchdir(&actions, configuration.workingDirectory)

        // Own process group (pgid == pid), default signal dispositions, empty signal mask, and close
        // every descriptor not set up via dup2 (no leaks between children spawned in parallel).
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attributes, &emptyMask)

        let cArgv = argv.map { strdup($0) } + [nil]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer {
            cArgv.forEach { free($0) }
            cEnv.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, &actions, &attributes, cArgv, cEnv)

        closeAll([stdinPipe.read, stdoutPipe.write, stderrPipe.write])
        guard result == 0 else {
            closeAll([stdinPipe.write, stdoutPipe.read, stderrPipe.read])
            throw .systemCallFailed(call: "posix_spawn", errno: result)
        }
        _ = fcntl(stdinPipe.write, F_SETNOSIGPIPE, 1)
        setNonBlocking(stdoutPipe.read)
        setNonBlocking(stderrPipe.read)
        return Spawned(pid: pid, stdinWrite: stdinPipe.write, stdoutRead: stdoutPipe.read, stderrRead: stderrPipe.read)
    }

    static func isExecutableFile(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        return access(path, X_OK) == 0
    }

    static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// Creates a pipe and immediately sets FD_CLOEXEC on both ends. macOS has no `pipe2`; the short
    /// window before `fcntl` only matters for foreign fork/exec calls without CLOEXEC_DEFAULT.
    private static func makePipe() throws(ProcessLaunchError) -> (read: Int32, write: Int32) {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw .systemCallFailed(call: "pipe", errno: errno) }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        return (fds[0], fds[1])
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }

    private static func closeAll(_ fds: [Int32]) {
        for fd in fds where fd >= 0 {
            close(fd)
        }
    }
}
