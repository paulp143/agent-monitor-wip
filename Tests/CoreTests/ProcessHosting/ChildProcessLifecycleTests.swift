import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ChildProcess: lifecycle and stop chain", .timeLimit(.minutes(1)), .reapsChildProcesses)
struct ChildProcessLifecycleTests {
    typealias Support = ProcessTestSupport

    @Test("Reports the exit code; an exit without stop is unexpected (D3)")
    func reportsExitCode() async throws {
        let process = try Support.shell("exit 7")
        let exit = try await Support.exit(of: process)
        #expect(exit == ProcessExit(termination: .exited(code: 7), stopRequested: false, stopStage: nil))
        #expect(exit.isUnexpected)
        #expect(process.currentState == .exited(exit))
    }

    @Test("Reports a crash by signal as signaled")
    func reportsSignal() async throws {
        let process = try Support.shell("kill -KILL $$")
        let exit = try await Support.exit(of: process)
        #expect(exit.termination == .signaled(signal: SIGKILL))
        #expect(exit.isUnexpected)
    }

    @Test("stop: child exits on stdin EOF, no signal needed")
    func stopViaStdinEOF() async throws {
        let process = try Support.launch(ProcessLaunchConfiguration(
            executablePath: "/bin/cat", workingDirectory: "/", environment: Support.environment))
        let exit = await process.stop(Support.stopPolicy(expecting: .closeStdin))
        #expect(exit == ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: .closeStdin))
        #expect(!exit.isUnexpected)
    }

    @Test("stop escalates to SIGINT when stdin EOF is ignored")
    func stopEscalatesToInterrupt() async throws {
        let process = try Support.shell("exec 0<&-; echo ready; exec sleep 30")
        #expect(try await Support.firstLine(process.stdoutLines).text == "ready")
        let exit = await process.stop(Support.stopPolicy(expecting: .interrupt))
        #expect(exit.termination == .signaled(signal: SIGINT))
        #expect(exit.stopStage == .interrupt)
    }

    @Test("stop escalates to SIGTERM when SIGINT is ignored")
    func stopEscalatesToTerminate() async throws {
        let process = try Support.shell("trap '' INT; echo ready; exec sleep 30")
        #expect(try await Support.firstLine(process.stdoutLines).text == "ready")
        let exit = await process.stop(Support.stopPolicy(expecting: .terminate))
        #expect(exit.termination == .signaled(signal: SIGTERM))
        #expect(exit.stopStage == .terminate)
    }

    @Test("stop escalates to SIGKILL when SIGINT and SIGTERM are ignored")
    func stopEscalatesToKill() async throws {
        let process = try Support.shell("trap '' INT TERM; echo ready; exec sleep 30")
        #expect(try await Support.firstLine(process.stdoutLines).text == "ready")
        let exit = await process.stop(Support.fastStop)
        #expect(exit.termination == .signaled(signal: SIGKILL))
        #expect(exit.stopStage == .kill)
    }

    @Test("stop also kills grandchildren in the group")
    func stopKillsGrandchildren() async throws {
        let process = try Support.shell("trap '' INT TERM; sleep 30 & echo $!; wait")
        let grandchild = try #require(pid_t(try await Support.firstLine(process.stdoutLines).text))
        await process.stop(Support.fastStop)
        #expect(await Support.waitUntilGone(grandchild))
    }

    @Test("signalGroup reaches a grandchild while the leader ignores the signal")
    func signalGroupReachesGrandchildren() async throws {
        // `trap ''` must come after `sleep 30 &`, otherwise the grandchild inherits the ignored TERM.
        let process = try Support.shell("sleep 30 & trap '' TERM; echo $!; wait; while :; do sleep 0.05; done")
        let grandchild = try #require(pid_t(try await Support.firstLine(process.stdoutLines).text))
        #expect(process.signalGroup(SIGTERM))
        #expect(await Support.waitUntilGone(grandchild, timeout: .seconds(3)))
        #expect(process.currentState == .running)
    }

    @Test("Unexpected exit: grandchildren are killed and their open pipe does not block")
    func unexpectedExitKillsGrandchildren() async throws {
        let process = try Support.shell("sleep 30 & echo $!; exit 3")
        let grandchild = try #require(pid_t(try await Support.firstLine(process.stdoutLines).text))
        let exit = try await Support.exit(of: process)
        #expect(exit.termination == .exited(code: 3))
        #expect(exit.isUnexpected)
        #expect(await Support.waitUntilGone(grandchild))
    }

    @Test("Escaped process (own group) holding the pipe: exit is reported after outputDrainTimeout")
    func escapedProcessDoesNotHang() async throws {
        let process = try Support.shell("set -m; sleep 30 & echo $!; exit 0", outputDrainTimeout: .milliseconds(300))
        let escaped = try #require(pid_t(try await Support.firstLine(process.stdoutLines).text))
        Support.adopt(escaped)
        let start = ContinuousClock.now
        let exit = try await Support.exit(of: process, timeout: .seconds(5))
        #expect(exit.termination == .exited(code: 0))
        #expect(ContinuousClock.now - start < .seconds(3))
        // The stream has finished although the escaped process still holds the pipe open.
        #expect(try await Support.collect(process.stdoutLines, timeout: .seconds(2)).isEmpty)
    }

    @Test("stop is idempotent and safe to call concurrently")
    func stopIsIdempotent() async throws {
        let process = try Support.shell("trap '' INT; echo ready; while :; do sleep 0.05; done")
        #expect(try await Support.firstLine(process.stdoutLines).text == "ready")
        async let first = process.stop(Support.fastStop)
        async let second = process.stop(Support.fastStop)
        let (a, b) = await (first, second)
        #expect(a == b)
        #expect(await process.stop(Support.fastStop) == a)
    }

    @Test("Cancelling the stopping task does not halt the chain")
    func stopSurvivesCancellation() async throws {
        let process = try Support.shell("trap '' INT; echo ready; while :; do sleep 0.05; done")
        #expect(try await Support.firstLine(process.stdoutLines).text == "ready")
        let stopper = Task { await process.stop(Support.stopPolicy(expecting: .terminate)) }
        stopper.cancel()
        let exit = try await Support.exit(of: process)
        #expect(exit.stopStage == .terminate)
        #expect(await stopper.value == exit)
    }

    @Test("stop after exit returns the known result, stopRequested stays false")
    func stopAfterExit() async throws {
        let process = try Support.shell("exit 0")
        let exit = try await Support.exit(of: process)
        #expect(await process.stop(Support.fastStop) == exit)
        #expect(exit.stopRequested == false)
        #expect(process.signalGroup(SIGTERM) == false)
    }

    @Test("waitForExit: cancellation throws CancellationError, the process keeps running")
    func waitForExitIsCancellable() async throws {
        let process = try Support.launch(ProcessLaunchConfiguration(
            executablePath: "/bin/cat", workingDirectory: "/", environment: Support.environment))
        let waiter = Task { try await process.waitForExit() }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(process.currentState == .running)
        #expect(await process.waitForExit(timeout: .milliseconds(50)) == nil)
        await process.stop(Support.fastStop)
    }

    @Test("Many concurrent waiters get the same result")
    func multipleWaiters() async throws {
        let process = try Support.shell("sleep 0.2; exit 4")
        let exits = try await withThrowingTaskGroup(of: ProcessExit.self) { group in
            for _ in 0..<20 {
                group.addTask { try await process.waitForExit() }
            }
            return try await group.reduce(into: [ProcessExit]()) { $0.append($1) }
        }
        #expect(exits.count == 20)
        #expect(Set(exits.map(\.termination)) == [.exited(code: 4)])
    }

    @Test("Decodes waitpid status", arguments: [
        (Int32(0x0700), ProcessTermination.exited(code: 7)),
        (Int32(0), .exited(code: 0)),
        (Int32(9), .signaled(signal: 9)),
        (Int32(0x8B), .signaled(signal: 11)),
    ])
    func decodesWaitStatus(status: Int32, expected: ProcessTermination) {
        #expect(ChildProcess.decode(status) == expected)
    }

    @Test("A failed reap is reported as unknown, never as a fake exit 0")
    func failedReapIsUnknown() {
        #expect(ChildProcess.termination(waitpidResult: -1, errno: ECHILD, status: 0) == .unknown(errno: ECHILD))
        #expect(ChildProcess.termination(waitpidResult: 42, errno: 0, status: 0x0700) == .exited(code: 7))
    }
}
