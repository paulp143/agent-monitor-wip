import Darwin
import Foundation
import Synchronization
import Testing
@testable import AgentMonitorCore

/// Helpers for process tests. Every test uses its own temporary directory (safe in parallel).
enum ProcessTestSupport {
    struct Timeout: Error {}

    /// Fast stop chain for tests.
    static let fastStop = StopPolicy(stdinGrace: .milliseconds(300), interruptGrace: .milliseconds(300), terminateGrace: .milliseconds(300))

    /// Stop chain for tests that assert which stage ends the process: the stages before `stage` stay short
    /// (they must be skipped), the expected stage gets a generous grace so a loaded machine cannot push the
    /// process into the next stage. Never makes a test pass for the wrong stage.
    static func stopPolicy(expecting stage: StopStage) -> StopPolicy {
        let short = Duration.milliseconds(300)
        let generous = Duration.seconds(5)
        switch stage {
        case .closeStdin: return StopPolicy(stdinGrace: generous, interruptGrace: short, terminateGrace: short)
        case .interrupt: return StopPolicy(stdinGrace: short, interruptGrace: generous, terminateGrace: short)
        case .terminate: return StopPolicy(stdinGrace: short, interruptGrace: short, terminateGrace: generous)
        case .kill: return fastStop
        }
    }

    /// New, unique temporary directory (physical path).
    static func makeTemporaryDirectory() throws -> String {
        let url = FileManager.default.temporaryDirectory.appending(path: "amw-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try #require(realpath(url.path(percentEncoded: false), nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        })
    }

    static func removeDirectory(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Extra argument of every shell child (it becomes `$0`); `pgrep -f amw-test-child` finds leftovers.
    static let childMarker = "amw-test-child"

    /// Launches a child and registers it with the current test's `ProcessRegistry`,
    /// so it is stopped when the test case ends.
    static func launch(_ configuration: ProcessLaunchConfiguration) throws -> ChildProcess {
        let process = try ChildProcess.launch(configuration)
        if let registry = ProcessRegistry.current {
            registry.register(process)
        } else {
            Issue.record("Child launched outside a .reapsChildProcesses scope; it may outlive the test")
        }
        return process
    }

    /// Hands a foreign PID (e.g. an escaped grandchild) to the registry; it gets SIGKILL at teardown.
    static func adopt(_ pid: pid_t) {
        ProcessRegistry.current?.adopt(pid)
    }

    /// Minimal environment for fake children.
    static let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]

    /// Starts `/bin/sh -c script`.
    static func shell(
        _ script: String,
        workingDirectory: String = "/",
        maxLineBytes: Int = ProcessLaunchConfiguration.defaultMaxLineBytes,
        outputDrainTimeout: Duration = .seconds(2)
    ) throws -> ChildProcess {
        try launch(ProcessLaunchConfiguration(
            executablePath: "/bin/sh",
            arguments: ["-c", script, childMarker],
            workingDirectory: workingDirectory,
            environment: environment,
            maxLineBytes: maxLineBytes,
            outputDrainTimeout: outputDrainTimeout
        ))
    }

    /// Collects all lines of a stream until it finishes, with a hard time limit.
    static func collect(_ stream: AsyncStream<ProcessLine>, timeout: Duration = .seconds(10)) async throws -> [ProcessLine] {
        try await withTimeout(timeout) {
            var lines: [ProcessLine] = []
            for await line in stream {
                lines.append(line)
            }
            return lines
        }
    }

    /// Reads exactly one line (e.g. "ready" or a PID), with a time limit.
    static func firstLine(_ stream: AsyncStream<ProcessLine>, timeout: Duration = .seconds(10)) async throws -> ProcessLine {
        try await withTimeout(timeout) {
            var iterator = stream.makeAsyncIterator()
            guard let line = await iterator.next() else { throw Timeout() }
            return line
        }
    }

    /// Waits for the process to end, with a time limit; kills it on timeout.
    static func exit(of process: ChildProcess, timeout: Duration = .seconds(10)) async throws -> ProcessExit {
        guard let exit = await process.waitForExit(timeout: timeout) else {
            await process.stop(.init(stdinGrace: .zero, interruptGrace: .zero, terminateGrace: .zero))
            throw Timeout()
        }
        return exit
    }

    /// Runs `operation` and fails with `Timeout` after `timeout`.
    static func withTimeout<T: Sendable>(_ timeout: Duration, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Timeout()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw Timeout() }
            return first
        }
    }

    /// `true` once no process with this PID exists any more (zombies are reaped by launchd).
    static func waitUntilGone(_ pid: pid_t, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if kill(pid, 0) == -1, errno == ESRCH { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// Every child a test launches is registered here and stopped when the test case ends,
/// also when it fails, throws or hits its time limit. Swift has no async `defer`.
final class ProcessRegistry: Sendable {
    @TaskLocal static var current: ProcessRegistry?

    private struct Entries {
        var processes: [ChildProcess] = []
        var foreignPIDs: [pid_t] = []
    }

    private let entries = Mutex(Entries())

    func register(_ process: ChildProcess) {
        entries.withLock { $0.processes.append(process) }
    }

    /// Only for processes known to be alive at teardown (e.g. an escaped `sleep 30`): they get SIGKILL.
    func adopt(_ pid: pid_t) {
        entries.withLock { $0.foreignPIDs.append(pid) }
    }

    func reapAll() async {
        let taken = entries.withLock { state in
            defer { state = Entries() }
            return state
        }
        for pid in taken.foreignPIDs {
            kill(pid, SIGKILL)
        }
        for process in taken.processes {
            await process.stop(ProcessTestSupport.fastStop)
        }
    }
}

/// Suite trait (recursive, so it is also a `TestTrait`): each test case gets its own `ProcessRegistry`;
/// all its children are reaped afterwards.
struct ReapChildProcessesTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        let registry = ProcessRegistry()
        do {
            try await ProcessRegistry.$current.withValue(registry) {
                try await function()
            }
        } catch {
            await registry.reapAll()
            throw error
        }
        await registry.reapAll()
    }
}

extension Trait where Self == ReapChildProcessesTrait {
    /// Stops every child process a test case launched through `ProcessTestSupport`, even on failure.
    static var reapsChildProcesses: Self { Self() }
}
