import Darwin
import Dispatch
import Foundation
import Synchronization

/// Hosts exactly one child process (e.g. an agent CLI), protocol-agnostic.
///
/// - The child runs in its own process group (pgid == pid). Signals always go to the whole group.
/// - stdin stays open until `closeStdin()` or `stop(_:)` closes it (S0: Claude aborts pending permission prompts otherwise).
/// - stdout and stderr arrive separately as lines (`stdoutLines`, `stderrLines`). Each stream supports exactly one
///   consumer; a caller that needs the lines in several places must fan them out itself.
/// - Both streams must be consumed for the whole lifetime of the process: they buffer without limit (only each
///   line is capped by `maxLineBytes`), so an unread `stderrLines` grows memory for the whole session.
/// - When the child exits, remaining group members are killed with `SIGKILL` before the child is reaped
///   (no orphans, no PID reuse). Then the host waits for EOF on the pipes, at most `outputDrainTimeout`.
///   Only then is the process reported as exited; by that time every line has been yielded.
public final class ChildProcess: Sendable {
    /// Process ID of the child, which is also the ID of its process group.
    public let pid: pid_t
    /// Lines from stdout. Finishes on EOF or when the pipe is force-closed after the process has exited.
    /// Single consumer; must be read continuously (unbounded buffer).
    public let stdoutLines: AsyncStream<ProcessLine>
    /// Lines from stderr, separate from stdout. Single consumer; must be read continuously even if unused
    /// (unbounded buffer).
    public let stderrLines: AsyncStream<ProcessLine>

    private let stdin: StdinWriter
    private let state: Mutex<State>

    private struct State {
        var exit: ProcessExit?
        /// From here on the child is being reaped; `killpg` is no longer safe.
        var reaping = false
        var stopRequested = false
        var stopStage: StopStage?
        var stopTask: Task<ProcessExit, Never>?
        var waiters: [UInt64: CheckedContinuation<ProcessExit, any Error>] = [:]
        var nextWaiterID: UInt64 = 0
    }

    private init(pid: pid_t, stdin: StdinWriter, stdout: LineReader, stderr: LineReader) {
        self.pid = pid
        self.stdin = stdin
        self.stdoutLines = stdout.lines
        self.stderrLines = stderr.lines
        self.state = Mutex(State())
    }

    /// Starts the process. Throws if it cannot be started.
    public static func launch(_ configuration: ProcessLaunchConfiguration) throws(ProcessLaunchError) -> ChildProcess {
        let spawned = try PosixSpawn.spawn(configuration)
        let label = "agent-monitor-whip.process.\(spawned.pid)"
        let readQueue = DispatchQueue(label: label + ".read")
        let outputDone = DispatchGroup()
        let stdout = LineReader(fileDescriptor: spawned.stdoutRead, maxLineBytes: configuration.maxLineBytes, queue: readQueue, group: outputDone)
        let stderr = LineReader(fileDescriptor: spawned.stderrRead, maxLineBytes: configuration.maxLineBytes, queue: readQueue, group: outputDone)
        let process = ChildProcess(
            pid: spawned.pid,
            stdin: StdinWriter(fileDescriptor: spawned.stdinWrite, label: label + ".stdin"),
            stdout: stdout,
            stderr: stderr
        )
        stdout.start()
        stderr.start()
        let drainTimeout = configuration.outputDrainTimeout
        let waiter = Thread { [process] in
            process.waitForChild(outputDone: outputDone, drainTimeout: drainTimeout, readers: [stdout, stderr])
        }
        waiter.name = label + ".wait"
        waiter.stackSize = 64 * 1024
        waiter.start()
        return process
    }

    /// Current state.
    public var currentState: ProcessState {
        state.withLock { $0.exit.map(ProcessState.exited) ?? .running }
    }

    /// Writes `line` plus `\n` to stdin. Lines are written in the order the calls reach the writer: ordering is only
    /// guaranteed for serialized callers (one awaiting caller after the other). Concurrent fire-and-forget
    /// `Task { try await send(...) }` calls can be reordered; a protocol adapter needs its own serial sender.
    /// - Throws: `ProcessIOError.invalidLine` if `line` contains `\n` (it would be several lines);
    ///   nothing is written in that case.
    public func send(line: String) async throws(ProcessIOError) {
        guard !line.contains("\n") else { throw .invalidLine }
        try await stdin.write(Data((line + "\n").utf8))
    }

    /// Writes raw bytes to stdin without appending anything.
    public func send(_ data: Data) async throws(ProcessIOError) {
        try await stdin.write(data)
    }

    /// Closes stdin (EOF for the child) after all previously sent data has been written.
    public func closeStdin() async {
        await stdin.closeAndWait()
    }

    /// Sends a signal to the whole process group. `false` if the child has already exited.
    @discardableResult
    public func signalGroup(_ signal: Int32) -> Bool {
        state.withLock { state in
            guard !state.reaping else { return false }
            return killpg(pid, signal) == 0
        }
    }

    /// Waits for the process to end. Any number of concurrent callers is allowed.
    /// - Throws: `CancellationError` if the waiting task is cancelled. The process keeps running.
    public func waitForExit() async throws -> ProcessExit {
        let id = state.withLock { state in
            state.nextWaiterID += 1
            return state.nextWaiterID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProcessExit, any Error>) in
                let immediate: Result<ProcessExit, any Error>? = state.withLock { state in
                    if let exit = state.exit { return .success(exit) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    state.waiters[id] = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let continuation = state.withLock { $0.waiters.removeValue(forKey: id) }
            continuation?.resume(throwing: CancellationError())
        }
    }

    /// Waits at most `timeout` for the process to end; `nil` if it is still running or the task is cancelled.
    public func waitForExit(timeout: Duration) async -> ProcessExit? {
        await withTaskGroup(of: ProcessExit?.self) { group in
            group.addTask { try? await self.waitForExit() }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Stops the process with the chain close stdin -> SIGINT -> SIGTERM -> SIGKILL (each sent to the group).
    ///
    /// Idempotent: further calls wait for the same chain. The chain runs to completion even if the
    /// calling task is cancelled. Returns only once the process has exited.
    @discardableResult
    public func stop(_ policy: StopPolicy = .standard) async -> ProcessExit {
        enum Next {
            case done(ProcessExit)
            case wait(Task<ProcessExit, Never>)
        }
        let next: Next = state.withLock { state in
            if let exit = state.exit { return .done(exit) }
            if let task = state.stopTask { return .wait(task) }
            state.stopRequested = true
            let task = Task { await self.runStopChain(policy) }
            state.stopTask = task
            return .wait(task)
        }
        switch next {
        case .done(let exit):
            return exit
        case .wait(let task):
            return await task.value
        }
    }

    // MARK: - Internal

    private func runStopChain(_ policy: StopPolicy) async -> ProcessExit {
        setStage(.closeStdin)
        stdin.close()
        if let exit = await waitForExit(timeout: policy.stdinGrace) { return exit }
        for (stage, signal, grace) in [(StopStage.interrupt, SIGINT, policy.interruptGrace), (.terminate, SIGTERM, policy.terminateGrace)] {
            setStage(stage)
            signalGroup(signal)
            if let exit = await waitForExit(timeout: grace) { return exit }
        }
        setStage(.kill)
        signalGroup(SIGKILL)
        while true {
            if let exit = await waitForExit(timeout: .seconds(1)) { return exit }
        }
    }

    private func setStage(_ stage: StopStage) {
        state.withLock { state in
            if state.exit == nil { state.stopStage = stage }
        }
    }

    /// Runs on a dedicated thread: blocks in `waitid` until the child ends.
    private func waitForChild(outputDone: DispatchGroup, drainTimeout: Duration, readers: [LineReader]) {
        var info = siginfo_t()
        var waitResult: Int32
        repeat {
            waitResult = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
        } while waitResult == -1 && errno == EINTR
        // On success the child is a zombie now: its pid and pgid cannot be reused, so it is safe to
        // kill what is left of the group (grandchildren) before reaping. If waitid failed (e.g. ECHILD
        // because something else reaped the child), the pid may already be reused: do not signal it.
        state.withLock { state in
            state.reaping = true
            if waitResult == 0 { _ = killpg(pid, SIGKILL) }
        }
        var status: Int32 = 0
        var reapResult: Int32
        repeat {
            reapResult = waitpid(pid, &status, 0)
        } while reapResult == -1 && errno == EINTR
        let termination = Self.termination(waitpidResult: reapResult, errno: reapResult == -1 ? errno : 0, status: status)

        if outputDone.wait(timeout: .now() + Self.dispatchInterval(drainTimeout)) == .timedOut {
            // A process outside the group keeps the pipes open: do not wait forever.
            readers.forEach { $0.forceClose() }
            outputDone.wait()
        }

        let (exit, waiters) = state.withLock { state in
            let exit = ProcessExit(termination: termination, stopRequested: state.stopRequested, stopStage: state.stopStage)
            state.exit = exit
            let waiters = state.waiters
            state.waiters = [:]
            return (exit, waiters)
        }
        stdin.close()
        for continuation in waiters.values {
            continuation.resume(returning: exit)
        }
    }

    /// Termination from the result of `waitpid`: `.unknown` if it failed, else the decoded status.
    static func termination(waitpidResult: Int32, errno code: Int32, status: Int32) -> ProcessTermination {
        waitpidResult == -1 ? .unknown(errno: code) : decode(status)
    }

    /// Decodes a `waitpid` status (the WIFEXITED macros are not available in Swift).
    static func decode(_ status: Int32) -> ProcessTermination {
        let low = status & 0x7f
        if low == 0 {
            return .exited(code: (status >> 8) & 0xff)
        }
        return .signaled(signal: low)
    }

    /// Converts a drain timeout for `DispatchGroup.wait`. Seconds are clamped to one day,
    /// so a huge configured value cannot overflow the nanosecond multiplication.
    static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        let (seconds, attoseconds) = duration.components
        let clamped = min(max(seconds, 0), 86_400)
        return .nanoseconds(Int(clamped) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
    }
}
