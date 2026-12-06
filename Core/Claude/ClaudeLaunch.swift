import Foundation

/// What a Claude Code process is started with.
public struct ClaudeLaunchOptions: Sendable, Hashable {
    /// Working directory of the process (canonical path, D10).
    public var project: Project
    /// CLI session id of a new session (`--session-id`). Ignored if `resumeSessionId` is set.
    public var sessionId: String?
    /// CLI session id to continue (`--resume`). Wins over `sessionId`: the two flags are exclusive.
    public var resumeSessionId: String?
    /// Model alias or name (`--model`); `nil` leaves the CLI default.
    public var model: String?
    /// Absolute path of the app-written prompt file (`--append-system-prompt-file`, D16); `nil` adds no flag.
    public var appendSystemPromptFile: String?

    public init(
        project: Project,
        sessionId: String? = nil,
        resumeSessionId: String? = nil,
        model: String? = nil,
        appendSystemPromptFile: String? = nil
    ) {
        self.project = project
        self.sessionId = sessionId
        self.resumeSessionId = resumeSessionId
        self.model = model
        self.appendSystemPromptFile = appendSystemPromptFile
    }
}

/// Builds the launch of a Claude Code process in stream-json mode.
public enum ClaudeLaunch {
    /// The argv after the executable (OPEN-7, H1 option A, D13): project and local settings are not loaded
    /// (`--setting-sources user`), permissions go through the stdio tool, and the permission mode is pinned.
    /// Deliberately no bypass mode, no `--bare` and no budget flag. D16 adds the app-written prompt file after the
    /// permission mode and before the model.
    public static func arguments(_ options: ClaudeLaunchOptions) -> [String] {
        var arguments = [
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
        if let promptFile = options.appendSystemPromptFile {
            arguments += ["--append-system-prompt-file", promptFile]
        }
        if let model = options.model {
            arguments += ["--model", model]
        }
        if let resume = options.resumeSessionId {
            arguments += ["--resume", resume]
        } else if let session = options.sessionId {
            arguments += ["--session-id", session]
        }
        return arguments
    }

    /// The complete launch configuration. `environment` is the final child environment: it is not merged with
    /// anything here (the App adds `ProcessEnvironment.accountOverrides` in S5).
    public static func configuration(
        executablePath: String,
        options: ClaudeLaunchOptions,
        environment: [String: String]
    ) -> ProcessLaunchConfiguration {
        ProcessLaunchConfiguration(
            executablePath: executablePath,
            arguments: arguments(options),
            workingDirectory: options.project.path,
            environment: environment
        )
    }
}
