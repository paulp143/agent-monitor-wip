import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ChildProcess: launch and I/O", .timeLimit(.minutes(1)), .reapsChildProcesses)
struct ChildProcessIOTests {
    typealias Support = ProcessTestSupport

    @Test("Lines written to stdin come back in order on stdout, stdin stays open")
    func echoRoundtrip() async throws {
        let process = try Support.launch(ProcessLaunchConfiguration(
            executablePath: "/bin/cat", workingDirectory: "/", environment: Support.environment))
        let collector = Task { try await Support.collect(process.stdoutLines) }
        for index in 0..<200 {
            try await process.send(line: "line \(index) – ü")
        }
        #expect(process.currentState == .running)
        await process.closeStdin()
        let lines = try await collector.value
        #expect(lines.map(\.text) == (0..<200).map { "line \($0) – ü" })
        let exit = try await Support.exit(of: process)
        #expect(exit.termination == .exited(code: 0))
        #expect(exit.isUnexpected)
    }

    @Test("Input larger than the pipe buffer does not block")
    func largePayloadRoundtrip() async throws {
        let process = try Support.launch(ProcessLaunchConfiguration(
            executablePath: "/bin/cat", workingDirectory: "/", environment: Support.environment))
        let collector = Task { try await Support.collect(process.stdoutLines) }
        let payload = String(repeating: "x", count: 1_000_000)
        try await process.send(line: payload)
        await process.closeStdin()
        let lines = try await collector.value
        #expect(lines.count == 1)
        #expect(lines.first?.bytes.count == 1_000_000)
        #expect(lines.first?.isTruncated == false)
        _ = try await Support.exit(of: process)
    }

    @Test("Keeps stdout and stderr separate")
    func separatesStderr() async throws {
        let process = try Support.shell("echo out1; echo err1 >&2; echo out2")
        async let out = Support.collect(process.stdoutLines)
        async let err = Support.collect(process.stderrLines)
        #expect(try await out.map(\.text) == ["out1", "out2"])
        #expect(try await err.map(\.text) == ["err1"])
        _ = try await Support.exit(of: process)
    }

    @Test("Delivers a last line without terminator")
    func deliversPartialLastLine() async throws {
        let process = try Support.shell("printf 'a\\nb'")
        #expect(try await Support.collect(process.stdoutLines).map(\.text) == ["a", "b"])
        _ = try await Support.exit(of: process)
    }

    @Test("Truncates an overlong line, following lines stay intact")
    func truncatesOverlongLine() async throws {
        let process = try Support.shell("head -c 5000 /dev/zero | tr '\\0' a; echo; echo next", maxLineBytes: 1000)
        let lines = try await Support.collect(process.stdoutLines)
        #expect(lines.count == 2)
        #expect(lines.first?.bytes == Data(repeating: UInt8(ascii: "a"), count: 1000))
        #expect(lines.first?.isTruncated == true)
        #expect(lines.last?.text == "next")
        _ = try await Support.exit(of: process)
    }

    @Test("Delivers a very long line (4 MiB) completely")
    func deliversVeryLongLine() async throws {
        let process = try Support.shell("head -c 4194304 /dev/zero | tr '\\0' b; echo")
        let lines = try await Support.collect(process.stdoutLines)
        #expect(lines.count == 1)
        #expect(lines.first?.bytes.count == 4_194_304)
        _ = try await Support.exit(of: process)
    }

    @Test("Keeps invalid UTF-8 as bytes")
    func keepsNonUTF8Bytes() async throws {
        let process = try Support.shell("printf '\\377abc\\n'")
        let lines = try await Support.collect(process.stdoutLines)
        #expect(lines.first?.bytes == Data([0xFF, 0x61, 0x62, 0x63]))
        #expect(lines.first?.text == "\u{FFFD}abc")
        _ = try await Support.exit(of: process)
    }

    @Test("Child sees exactly the given environment")
    func passesExactEnvironment() async throws {
        let environment = ProcessEnvironment.make(
            base: ["HOME": "/nonexistent/amw-fake-home", "SECRET_TOKEN": "x", "PATH": "/evil"],
            searchPath: ["/usr/bin", "/bin"]
        )
        let process = try Support.launch(ProcessLaunchConfiguration(
            executablePath: "/usr/bin/env", workingDirectory: "/", environment: environment))
        let lines = try await Support.collect(process.stdoutLines)
        #expect(Set(lines.map(\.text)) == ["HOME=/nonexistent/amw-fake-home", "PATH=/usr/bin:/bin"])
        _ = try await Support.exit(of: process)
    }

    @Test("Sets the working directory")
    func setsWorkingDirectory() async throws {
        let directory = try Support.makeTemporaryDirectory()
        defer { Support.removeDirectory(directory) }
        let process = try Support.launch(ProcessLaunchConfiguration(
            executablePath: "/bin/pwd", arguments: ["-P"], workingDirectory: directory, environment: Support.environment))
        #expect(try await Support.collect(process.stdoutLines).map(\.text) == [directory])
        _ = try await Support.exit(of: process)
    }

    @Test("Child runs in its own process group")
    func runsInOwnProcessGroup() async throws {
        let process = try Support.shell("ps -o pgid= -p $$")
        let lines = try await Support.collect(process.stdoutLines)
        #expect(lines.first?.text.trimmingCharacters(in: .whitespaces) == String(process.pid))
        #expect(getpgid(process.pid) != getpgrp())
        _ = try await Support.exit(of: process)
    }

    @Test("Child inherits no open descriptors besides 0, 1, 2")
    func doesNotLeakDescriptors() async throws {
        let process = try Support.shell("for fd in 3 4 5 6 7 8 9; do if (: <&$fd) 2>/dev/null; then echo open $fd; fi; done; echo done")
        #expect(try await Support.collect(process.stdoutLines).map(\.text) == ["done"])
        _ = try await Support.exit(of: process)
    }

    @Test("Sending after closeStdin fails with stdinClosed")
    func sendAfterCloseFails() async throws {
        let process = try Support.launch(ProcessLaunchConfiguration(
            executablePath: "/bin/cat", workingDirectory: "/", environment: Support.environment))
        await process.closeStdin()
        await #expect(throws: ProcessIOError.stdinClosed) {
            try await process.send(line: "too late")
        }
        _ = try await Support.exit(of: process)
    }

    @Test("A line with an embedded newline is rejected, nothing is written")
    func sendRejectsEmbeddedNewline() async throws {
        let process = try Support.launch(ProcessLaunchConfiguration(
            executablePath: "/bin/cat", workingDirectory: "/", environment: Support.environment))
        let collector = Task { try await Support.collect(process.stdoutLines) }
        await #expect(throws: ProcessIOError.invalidLine) {
            try await process.send(line: "two\nlines")
        }
        try await process.send(line: "ok")
        await process.closeStdin()
        #expect(try await collector.value.map(\.text) == ["ok"])
        _ = try await Support.exit(of: process)
    }

    @Test("A huge output drain timeout does not overflow")
    func hugeDrainTimeoutIsClamped() {
        let interval = ChildProcess.dispatchInterval(.seconds(Int64.max))
        #expect(interval != .never)
    }

    @Test("Sending to an exited child fails without SIGPIPE")
    func sendToDeadChildFails() async throws {
        let process = try Support.shell("exec 0<&-; exit 0")
        _ = try await Support.exit(of: process)
        await #expect(throws: ProcessIOError.self) {
            try await process.send(line: "nobody reads")
        }
    }

    @Test("Launch failures", arguments: [
        ("relative/path", "/", ProcessLaunchError.executablePathNotAbsolute("relative/path")),
        ("/nonexistent/amw-no-such-tool", "/", .executableNotFound("/nonexistent/amw-no-such-tool")),
        ("/etc/hosts", "/", .executableNotFound("/etc/hosts")),
        ("/bin", "/", .executableNotFound("/bin")),
        ("/bin/echo", "/nonexistent-dir-amw", .workingDirectoryNotFound("/nonexistent-dir-amw")),
        // Swift truncates strings at NUL when bridging to C, so these must be rejected before any syscall.
        ("/bin/echo\0x", "/", .executableNotFound("/bin/echo\0x")),
        ("/bin/echo", "/\0x", .workingDirectoryNotFound("/\0x")),
    ])
    func launchFailures(path: String, directory: String, expected: ProcessLaunchError) {
        #expect(throws: expected) {
            try ChildProcess.launch(ProcessLaunchConfiguration(
                executablePath: path, workingDirectory: directory, environment: Support.environment))
        }
    }

    @Test("Rejects a NUL byte in an argument and reports only its index, never its content")
    func rejectsNulInArgument() {
        let error = #expect(throws: ProcessLaunchError.invalidArgument(index: 1)) {
            try ChildProcess.launch(ProcessLaunchConfiguration(
                executablePath: "/bin/echo", arguments: ["ok", "secret-token\0b"], workingDirectory: "/", environment: Support.environment))
        }
        #expect(!String(describing: error).contains("secret-token"))
    }

    @Test("Rejects an invalid environment entry and reports only the name, never the value")
    func rejectsInvalidEnvironment() {
        let error = #expect(throws: ProcessLaunchError.invalidEnvironmentVariable(name: "API_TOKEN")) {
            try ChildProcess.launch(ProcessLaunchConfiguration(
                executablePath: "/bin/echo", workingDirectory: "/", environment: ["API_TOKEN": "secret-value\0x"]))
        }
        #expect(!String(describing: error).contains("secret-value"))
    }

    @Test("An environment name with = is reported only up to the =")
    func environmentNameWithEqualsIsTruncatedInError() {
        let error = #expect(throws: ProcessLaunchError.invalidEnvironmentVariable(name: "TOKEN")) {
            try ChildProcess.launch(ProcessLaunchConfiguration(
                executablePath: "/bin/echo", workingDirectory: "/", environment: ["TOKEN=secret-abc": "v"]))
        }
        #expect(!String(describing: error).contains("secret-abc"))
    }

    @Test("A failing posix_spawn setup call becomes systemCallFailed")
    func spawnSetupFailureIsReported() {
        #expect(throws: ProcessLaunchError.systemCallFailed(call: "posix_spawnattr_setpgroup", errno: EINVAL)) {
            try PosixSpawn.requireZero(EINVAL, call: "posix_spawnattr_setpgroup")
        }
        #expect(throws: Never.self) { try PosixSpawn.requireZero(0, call: "posix_spawnattr_setpgroup") }
    }

    @Test("stop returns while a large send is blocked on a child that never reads; send then fails")
    func stopWhileSendIsBlocked() async throws {
        // The child reads exactly one byte (proof that the big write has started), then never reads again,
        // so the rest of a write bigger than the pipe buffer blocks.
        let process = try Support.shell(
            "echo ready; dd bs=1 count=1 of=/dev/null 2>/dev/null; echo got; while :; do sleep 0.05; done")
        #expect(try await Support.firstLine(process.stdoutLines).text == "ready")
        let big = Data(repeating: UInt8(ascii: "x"), count: 4 * 1024 * 1024)
        let sender = Task { () -> Result<Void, ProcessIOError> in
            do throws(ProcessIOError) {
                try await process.send(big)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        #expect(try await Support.firstLine(process.stdoutLines).text == "got")
        let exit = try await Support.withTimeout(.seconds(10)) { await process.stop(Support.fastStop) }
        #expect(exit.stopRequested)
        let result = try await Support.withTimeout(.seconds(10)) { await sender.value }
        if case .failure(let error) = result {
            #expect(error == .writeFailed(errno: EPIPE))
        } else {
            Issue.record("The blocked send succeeded although the child never read its stdin")
        }
        await #expect(throws: ProcessIOError.self) {
            try await process.send(line: "after stop")
        }
    }
}
