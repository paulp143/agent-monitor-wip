import Foundation
import Synchronization
import Testing
@testable import AgentMonitorCore

@Suite("ClaudeLauncher")
struct ClaudeLauncherTests {
    private let project = Project(directory: URL(filePath: "/usr", directoryHint: .isDirectory))

    @Test("environment contains HOME and SHELL from the account and no PATH from base")
    func environmentFromAccount() {
        let environment = ClaudeLauncher.environment(
            base: ["PATH": "/base/only", "HOME": "/base/home", "LANG": "C"],
            account: UserAccount(homeDirectory: "/Users/tester", loginShell: "/bin/zsh"),
            searchPath: ["/usr/bin", "/usr/bin"]
        )

        #expect(environment["HOME"] == "/Users/tester")
        #expect(environment["SHELL"] == "/bin/zsh")
        #expect(environment["PATH"] == "/usr/bin")
        #expect(environment["LANG"] == "C")
    }

    @Test("configuration argv equals ClaudeLaunch.arguments")
    func argvIsClaudeLaunchArguments() {
        let request = LaunchRequest(project: project, newCliSessionId: "11111111-1111-4111-8111-111111111111")
        let configuration = ClaudeLauncher.configuration(for: request, executablePath: "/bin/claude", environment: [:])

        let expected = ClaudeLaunch.arguments(ClaudeLaunchOptions(
            project: project, sessionId: "11111111-1111-4111-8111-111111111111"
        ))
        #expect(configuration.arguments == expected)
        #expect(configuration.executablePath == "/bin/claude")
    }

    @Test("a new request passes --session-id, a resumed one --resume")
    func newAndResumedFlags() throws {
        let created = ClaudeLauncher.configuration(
            for: LaunchRequest(project: project, newCliSessionId: "new-1"),
            executablePath: "/bin/claude", environment: [:]
        )
        #expect(try value(after: "--session-id", in: created.arguments) == "new-1")
        #expect(!created.arguments.contains("--resume"))

        let resumed = ClaudeLauncher.configuration(
            for: LaunchRequest(project: project, resumeCliSessionId: "cli-2"),
            executablePath: "/bin/claude", environment: [:]
        )
        #expect(try value(after: "--resume", in: resumed.arguments) == "cli-2")
        #expect(!resumed.arguments.contains("--session-id"))
    }

    @Test("cwd is project.path")
    func workingDirectoryIsProject() {
        let configuration = ClaudeLauncher.configuration(
            for: LaunchRequest(project: project, newCliSessionId: "new-1"),
            executablePath: "/bin/claude", environment: ["K": "V"]
        )
        #expect(configuration.workingDirectory == project.path)
        #expect(configuration.environment == ["K": "V"])
    }

    /// The argument that follows `flag`.
    private func value(after flag: String, in arguments: [String]) throws -> String {
        let index = try #require(arguments.firstIndex(of: flag))
        return arguments[index + 1]
    }

    /// The S5 argv for a new session, without `--model` (D13).
    private let s5Arguments = [
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--verbose",
        "--setting-sources", "user",
        "--strict-mcp-config",
        "--disable-slash-commands",
        "--permission-prompts", "host",
        "--permission-prompt-tool", "stdio",
        "--permission-mode", "default",
    ]

    @Test("model nil gives exactly the S5 argv")
    func modelNilIsS5Argv() {
        let configuration = ClaudeLauncher.configuration(
            for: LaunchRequest(project: project, newCliSessionId: "new-1"),
            executablePath: "/bin/claude", environment: [:]
        )

        #expect(configuration.arguments == s5Arguments + ["--session-id", "new-1"])
    }

    @Test("model sonnet inserts --model sonnet before --session-id")
    func modelInsertedBeforeSessionId() {
        let configuration = ClaudeLauncher.configuration(
            for: LaunchRequest(project: project, newCliSessionId: "new-1", model: .sonnet),
            executablePath: "/bin/claude", environment: [:]
        )

        #expect(configuration.arguments == s5Arguments + ["--model", "sonnet", "--session-id", "new-1"])
    }

    @Test("a resumed request keeps --model")
    func resumedRequestKeepsModel() {
        let configuration = ClaudeLauncher.configuration(
            for: LaunchRequest(project: project, resumeCliSessionId: "cli-2", model: .haiku),
            executablePath: "/bin/claude", environment: [:]
        )

        #expect(configuration.arguments == s5Arguments + ["--model", "haiku", "--resume", "cli-2"])
    }
}

extension ClaudeLauncherTests {
    @Test("launch reports the child pid", .reapsChildProcesses)
    func launchReportsChildPid() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        // A fake CLI: a shell script that becomes sleep, so the pid of the child stays the pid of the process.
        let script = directory + "/fake-claude"
        try "#!/bin/sh\nexec /bin/sleep 5\n".write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let launcher = ClaudeLauncher(
            locator: ExecutableLocator(searchDirectories: [], loginShell: nil),
            baseEnvironment: ProcessTestSupport.environment,
            account: nil,
            configuredPath: script
        )
        let request = LaunchRequest(
            project: Project(directory: URL(filePath: directory, directoryHint: .isDirectory)),
            newCliSessionId: "11111111-1111-4111-8111-111111111111"
        )

        let launched = try await launcher.launch(request)
        let pid = try #require(launched.processID)
        #expect(pid > 0)
        #expect(ProcessAncestry.chain(from: pid).contains(getpid()))
        await launched.handle.stopSession()
    }

    @Test("the configured path is read on every launch", .reapsChildProcesses)
    func providerIsReadOnEveryLaunch() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        for name in ["fake-a", "fake-b"] {
            let script = directory + "/" + name
            try "#!/bin/sh\nexec /bin/sleep 5\n".write(toFile: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        }
        let current = Mutex(directory + "/fake-a")
        let calls = Mutex(0)
        let launcher = ClaudeLauncher(
            locator: ExecutableLocator(searchDirectories: [], loginShell: nil),
            baseEnvironment: ProcessTestSupport.environment,
            account: nil,
            configuredPathProvider: {
                calls.withLock { $0 += 1 }
                return current.withLock { $0 }
            }
        )
        let request = LaunchRequest(
            project: Project(directory: URL(filePath: directory, directoryHint: .isDirectory)),
            newCliSessionId: "11111111-1111-4111-8111-111111111111"
        )

        let first = try await launcher.launch(request)
        current.withLock { $0 = directory + "/fake-b" }
        let second = try await launcher.launch(request)
        #expect(calls.withLock { $0 } == 2)
        await first.handle.stopSession()
        await second.handle.stopSession()

        let missing = directory + "/missing"
        current.withLock { $0 = missing }
        await #expect(throws: ExecutableLocatorError.configuredPathNotExecutable(missing)) {
            _ = try await launcher.launch(request)
        }
    }
}
