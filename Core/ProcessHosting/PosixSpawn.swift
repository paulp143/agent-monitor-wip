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
        // Swift truncates a String at the first NUL when bridging to C, so a path like "/bin/echo\0x"
        // would silently stat and run "/bin/echo". Reject NUL before any system call sees the path.
        guard !path.utf8.contains(0) else { throw .executableNotFound(path) }
        guard !configuration.workingDirectory.utf8.contains(0) else {
            throw .workingDirectoryNotFound(configuration.workingDirectory)
        }
        guard path.hasPrefix("/") else { throw .executablePathNotAbsolute(path) }
        guard isExecutableFile(path) else { throw .executableNotFound(path) }
        guard isDirectory(configuration.workingDirectory) else {
            throw .workingDirectoryNotFound(configuration.workingDirectory)
        }
        for (index, argument) in configuration.arguments.enumerated() where argument.utf8.contains(0) {
            throw .invalidArgument(index: index)
        }
        let argv = [path] + configuration.arguments
        var envStrings: [String] = []
        for (key, value) in configuration.environment.sorted(by: { $0.key < $1.key }) {
            guard !key.isEmpty, !key.contains("="), !key.utf8.contains(0), !value.utf8.contains(0) else {
                // Report only the part before "=": a malformed name may carry a value after it.
                let reported = key.utf8.contains(0) ? "<name contains NUL>" : String(key.prefix { $0 != "=" })
                throw .invalidEnvironmentVariable(name: reported)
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

        let allPipeEnds = [stdinPipe.read, stdinPipe.write, stdoutPipe.read, stdoutPipe.write, stderrPipe.read, stderrPipe.write]

        var actions = posix_spawn_file_actions_t(bitPattern: 0)
        var attributes = posix_spawnattr_t(bitPattern: 0)
        do {
            try requireZero(posix_spawn_file_actions_init(&actions), call: "posix_spawn_file_actions_init")
        } catch {
            closeAll(allPipeEnds)
            throw error
        }
        do {
            try requireZero(posix_spawnattr_init(&attributes), call: "posix_spawnattr_init")
        } catch {
            posix_spawn_file_actions_destroy(&actions)
            closeAll(allPipeEnds)
            throw error
        }
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        // Every setup call is checked: a child that silently missed its own process group could make a later
        // killpg hit unrelated processes, and a missed chdir would run the agent in the wrong directory.
        do {
            try requireZero(posix_spawn_file_actions_adddup2(&actions, stdinPipe.read, STDIN_FILENO), call: "posix_spawn_file_actions_adddup2")
            try requireZero(posix_spawn_file_actions_adddup2(&actions, stdoutPipe.write, STDOUT_FILENO), call: "posix_spawn_file_actions_adddup2")
            try requireZero(posix_spawn_file_actions_adddup2(&actions, stderrPipe.write, STDERR_FILENO), call: "posix_spawn_file_actions_adddup2")
            try requireZero(posix_spawn_file_actions_addchdir(&actions, configuration.workingDirectory), call: "posix_spawn_file_actions_addchdir")

            // Own process group (pgid == pid), default signal dispositions, empty signal mask, and close
            // every descriptor not set up via dup2 (no leaks between children spawned in parallel).
            let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
            try requireZero(posix_spawnattr_setflags(&attributes, Int16(flags)), call: "posix_spawnattr_setflags")
            try requireZero(posix_spawnattr_setpgroup(&attributes, 0), call: "posix_spawnattr_setpgroup")
            var defaultSignals = sigset_t()
            sigfillset(&defaultSignals)
            try requireZero(posix_spawnattr_setsigdefault(&attributes, &defaultSignals), call: "posix_spawnattr_setsigdefault")
            var emptyMask = sigset_t()
            sigemptyset(&emptyMask)
            try requireZero(posix_spawnattr_setsigmask(&attributes, &emptyMask), call: "posix_spawnattr_setsigmask")
        } catch {
            closeAll(allPipeEnds)
            throw error
        }

        // A failed strdup must not pass a silently truncated argv/envp to posix_spawn: fail the launch instead.
        let cArgv: [UnsafeMutablePointer<CChar>?]
        do {
            cArgv = try duplicateCStrings(argv, using: { strdup($0) }, release: { free($0) })
        } catch {
            closeAll(allPipeEnds)
            throw error
        }
        let cEnv: [UnsafeMutablePointer<CChar>?]
        do {
            cEnv = try duplicateCStrings(envStrings, using: { strdup($0) }, release: { free($0) })
        } catch {
            cArgv.forEach { free($0) }
            closeAll(allPipeEnds)
            throw error
        }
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

    /// Turns the return code of a `posix_spawn*` setup call into a `ProcessLaunchError`.
    /// These calls return the error number directly instead of setting `errno`.
    static func requireZero(_ result: Int32, call: String) throws(ProcessLaunchError) {
        guard result == 0 else { throw .systemCallFailed(call: call, errno: result) }
    }

    /// Duplicates every string with `dup` and appends the `nil` terminator that `posix_spawn` expects.
    /// If one duplication fails (`dup` returns `nil`, e.g. `strdup` on ENOMEM), the copies made so far are
    /// released with `release` and `systemCallFailed(call: "strdup", errno: ENOMEM)` is thrown.
    /// Production passes `strdup` and `free`; tests pass counting closures.
    static func duplicateCStrings(
        _ strings: [String],
        using dup: (String) -> UnsafeMutablePointer<CChar>?,
        release: (UnsafeMutablePointer<CChar>) -> Void
    ) throws(ProcessLaunchError) -> [UnsafeMutablePointer<CChar>?] {
        var copies: [UnsafeMutablePointer<CChar>] = []
        for string in strings {
            guard let copy = dup(string) else {
                copies.forEach(release)
                throw .systemCallFailed(call: "strdup", errno: ENOMEM)
            }
            copies.append(copy)
        }
        return copies.map { Optional($0) } + [nil]
    }

    /// False for paths containing NUL: C bridging would truncate them and check a different file.
    static func isExecutableFile(_ path: String) -> Bool {
        guard !path.utf8.contains(0) else { return false }
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        return access(path, X_OK) == 0
    }

    /// False for paths containing NUL (see `isExecutableFile`).
    static func isDirectory(_ path: String) -> Bool {
        guard !path.utf8.contains(0) else { return false }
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
