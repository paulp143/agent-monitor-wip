import Foundation

/// Everything needed to start a child process. Nothing is inherited implicitly:
/// the child sees exactly `environment` (see `ProcessEnvironment`).
public struct ProcessLaunchConfiguration: Sendable, Hashable {
    /// Default line limit: 32 MiB. Longer lines are truncated (`ProcessLine.isTruncated`).
    public static let defaultMaxLineBytes = 32 * 1024 * 1024

    /// Absolute path of the program. It is not looked up in PATH (use `ExecutableLocator` for that).
    public var executablePath: String
    /// Arguments without argv[0]. argv[0] is `executablePath`.
    public var arguments: [String]
    /// Working directory of the child. Must exist.
    public var workingDirectory: String
    /// Complete environment of the child.
    public var environment: [String: String]
    /// Maximum length of one output line in bytes.
    public var maxLineBytes: Int
    /// How long to wait for EOF on stdout/stderr after the child has exited before the pipes are
    /// closed forcibly (e.g. because an escaped grandchild keeps them open).
    public var outputDrainTimeout: Duration

    public init(
        executablePath: String,
        arguments: [String] = [],
        workingDirectory: String,
        environment: [String: String],
        maxLineBytes: Int = ProcessLaunchConfiguration.defaultMaxLineBytes,
        outputDrainTimeout: Duration = .seconds(2)
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.maxLineBytes = maxLineBytes
        self.outputDrainTimeout = outputDrainTimeout
    }
}

/// The process could not be started ("failed to launch").
public enum ProcessLaunchError: Error, Sendable, Hashable {
    /// `executablePath` is not an absolute path.
    case executablePathNotAbsolute(String)
    /// There is no executable regular file at the path.
    case executableNotFound(String)
    /// The working directory does not exist or is not a directory.
    case workingDirectoryNotFound(String)
    /// The argument at this index of `arguments` contains a NUL byte. Only the index is reported,
    /// never the content: arguments can carry prompts or secrets that must not end up in logs.
    case invalidArgument(index: Int)
    /// An environment entry is invalid: empty name, `=` or NUL in the name, or NUL in the value.
    /// Only the name (up to a first `=`) is reported, never the value.
    case invalidEnvironmentVariable(name: String)
    /// A system call (`pipe`, `posix_spawn`, ...) failed.
    case systemCallFailed(call: String, errno: Int32)
}

/// How the process ended.
public enum ProcessTermination: Sendable, Hashable {
    /// Normal exit with an exit code.
    case exited(code: Int32)
    /// Terminated by a signal, e.g. `SIGKILL` (9) or `SIGSEGV` (11).
    case signaled(signal: Int32)
    /// The process ended, but its status could not be collected (e.g. `ECHILD` because
    /// something else reaped it). Reported instead of a misleading exit code.
    case unknown(errno: Int32)
}

/// Stage of the stop chain in `ChildProcess.stop(_:)`, in this order.
public enum StopStage: Int, Sendable, Hashable, Comparable, CaseIterable {
    /// stdin closed (EOF); the child is expected to exit on its own.
    case closeStdin
    /// `SIGINT` sent to the process group.
    case interrupt
    /// `SIGTERM` sent to the process group.
    case terminate
    /// `SIGKILL` sent to the process group.
    case kill

    public static func < (lhs: StopStage, rhs: StopStage) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Result of a finished process.
public struct ProcessExit: Sendable, Hashable {
    /// Exit code or signal.
    public let termination: ProcessTermination
    /// `true` if `stop(_:)` was called before the process ended.
    public let stopRequested: Bool
    /// Last stop-chain stage reached before the process ended; `nil` without a stop request.
    public let stopStage: StopStage?

    public init(termination: ProcessTermination, stopRequested: Bool, stopStage: StopStage?) {
        self.termination = termination
        self.stopRequested = stopRequested
        self.stopStage = stopStage
    }

    /// Unexpected end (D3 "crash"): the process ended without the app stopping it.
    /// This includes exit code 0, because a hosted agent with open stdin does not exit by itself.
    public var isUnexpected: Bool { !stopRequested }
}

/// Grace periods of the stop chain: close stdin -> SIGINT -> SIGTERM -> SIGKILL.
public struct StopPolicy: Sendable, Hashable {
    /// Wait after closing stdin.
    public var stdinGrace: Duration
    /// Wait after `SIGINT`.
    public var interruptGrace: Duration
    /// Wait after `SIGTERM`. `SIGKILL` follows.
    public var terminateGrace: Duration

    public init(stdinGrace: Duration, interruptGrace: Duration, terminateGrace: Duration) {
        self.stdinGrace = stdinGrace
        self.interruptGrace = interruptGrace
        self.terminateGrace = terminateGrace
    }

    /// Default: 3 s / 3 s / 2 s, so at most about 8 s until `SIGKILL`.
    public static let standard = StopPolicy(stdinGrace: .seconds(3), interruptGrace: .seconds(3), terminateGrace: .seconds(2))
}

/// Error while writing to stdin.
public enum ProcessIOError: Error, Sendable, Hashable {
    /// stdin is already closed (`closeStdin()`, `stop(_:)` or the process has exited).
    case stdinClosed
    /// `write(2)` failed, e.g. `EPIPE` because the child no longer reads.
    case writeFailed(errno: Int32)
    /// `send(line:)` got a line that contains `\n`; nothing was written.
    case invalidLine
}

/// Lifecycle of a started process. "Failed to launch" is not a state but a
/// `ProcessLaunchError` thrown by `ChildProcess.launch(_:)`.
public enum ProcessState: Sendable, Hashable {
    case running
    case exited(ProcessExit)
}
