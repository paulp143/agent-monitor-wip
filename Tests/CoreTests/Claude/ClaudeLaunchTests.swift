import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ClaudeLaunch", .timeLimit(.minutes(1)))
struct ClaudeLaunchTests {
    /// The fixed part of the argv (OPEN-7, H1 option A, D13), in order, before the optional model and session flags.
    /// Project and local settings are not loaded (`--setting-sources user`), and the permission mode is pinned.
    static let fixedArguments = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--setting-sources", "user", "--strict-mcp-config", "--disable-slash-commands",
        "--permission-prompts", "host", "--permission-prompt-tool", "stdio",
        "--permission-mode", "default",
    ]

    private func makeProject() throws -> (project: Project, directory: String) {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        return (Project(directory: URL(filePath: directory, directoryHint: .isDirectory)), directory)
    }

    @Test("a new session passes exactly the OPEN-7 argv in order")
    func newSessionArgv() throws {
        let (project, directory) = try makeProject()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let withoutModel = ClaudeLaunch.arguments(ClaudeLaunchOptions(project: project, sessionId: "session-1"))
        #expect(withoutModel == Self.fixedArguments + ["--session-id", "session-1"])
        let withModel = ClaudeLaunch.arguments(ClaudeLaunchOptions(project: project, sessionId: "session-1", model: "haiku"))
        #expect(withModel == Self.fixedArguments + ["--model", "haiku", "--session-id", "session-1"])
    }

    @Test("resume passes --resume and no --session-id")
    func resumeArgv() throws {
        let (project, directory) = try makeProject()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let arguments = ClaudeLaunch.arguments(ClaudeLaunchOptions(project: project, resumeSessionId: "session-2", model: "haiku"))
        #expect(arguments == Self.fixedArguments + ["--model", "haiku", "--resume", "session-2"])
        #expect(!arguments.contains("--session-id"))
    }

    @Test("when both session ids are set, resume wins (--session-id and --resume are exclusive)")
    func resumeWinsOverSessionId() throws {
        let (project, directory) = try makeProject()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let arguments = ClaudeLaunch.arguments(ClaudeLaunchOptions(project: project, sessionId: "new", resumeSessionId: "old"))
        #expect(arguments == Self.fixedArguments + ["--resume", "old"])
    }

    @Test("argv contains no budget flag, no bypass mode and never loads project settings")
    func argvHasNoForbiddenFlags() throws {
        let (project, directory) = try makeProject()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let arguments = ClaudeLaunch.arguments(ClaudeLaunchOptions(project: project, sessionId: "s", model: "haiku"))
        #expect(!arguments.contains("project"), "argv loads project settings")
        #expect(!arguments.contains("bypassPermissions"), "argv contains bypassPermissions")
        for forbidden in ["--max-budget-usd", "--dangerously-skip-permissions", "--bare"] {
            #expect(!arguments.contains(forbidden), "argv contains \(forbidden)")
        }
    }

    @Test("the working directory is the canonical project path and the environment is passed unchanged")
    func configurationUsesProjectPath() throws {
        let (project, directory) = try makeProject()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let environment = ["HOME": "/Users/example", "PATH": "/usr/bin:/bin"]
        let configuration = ClaudeLaunch.configuration(
            executablePath: "/opt/homebrew/bin/claude",
            options: ClaudeLaunchOptions(project: project, sessionId: "s"),
            environment: environment
        )
        #expect(configuration.executablePath == "/opt/homebrew/bin/claude")
        #expect(configuration.workingDirectory == project.path)
        #expect(configuration.workingDirectory == directory)
        #expect(configuration.environment == environment)
        #expect(configuration.arguments == ClaudeLaunch.arguments(ClaudeLaunchOptions(project: project, sessionId: "s")))
    }

    @Test("the prompt file flag sits after the permission mode and before the model")
    func promptFileArgv() throws {
        let (project, directory) = try makeProject()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let argv = ClaudeLaunch.arguments(ClaudeLaunchOptions(
            project: project,
            sessionId: "session-1",
            model: "haiku",
            appendSystemPromptFile: "/data/launch/prompt.md"
        ))
        #expect(argv == Self.fixedArguments
            + ["--append-system-prompt-file", "/data/launch/prompt.md", "--model", "haiku", "--session-id", "session-1"])
    }

    @Test("without a file the argv is unchanged")
    func withoutPromptFileArgvIsUnchanged() throws {
        let (project, directory) = try makeProject()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let argv = ClaudeLaunch.arguments(ClaudeLaunchOptions(project: project, sessionId: "session-1", model: "haiku"))
        #expect(argv == Self.fixedArguments + ["--model", "haiku", "--session-id", "session-1"])
        #expect(!argv.contains("--append-system-prompt-file"))
    }
}
