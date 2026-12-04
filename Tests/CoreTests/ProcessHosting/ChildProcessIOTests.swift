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
    ])
    func launchFailures(path: String, directory: String, expected: ProcessLaunchError) {
        #expect(throws: expected) {
            try ChildProcess.launch(ProcessLaunchConfiguration(
                executablePath: path, workingDirectory: directory, environment: Support.environment))
        }
    }

    @Test("Rejects a NUL byte in an argument")
    func rejectsNulInArgument() {
        #expect(throws: ProcessLaunchError.invalidArgument("a\0b")) {
            try ChildProcess.launch(ProcessLaunchConfiguration(
                executablePath: "/bin/echo", arguments: ["a\0b"], workingDirectory: "/", environment: Support.environment))
        }
    }
}
