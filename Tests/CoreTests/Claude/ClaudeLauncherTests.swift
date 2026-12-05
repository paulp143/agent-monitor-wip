import Foundation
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
}
