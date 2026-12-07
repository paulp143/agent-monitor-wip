import Foundation

/// Starts `claude` in stream-json mode (D1, D13). The argv comes from `ClaudeLaunch.arguments` only.
public struct ClaudeLauncher: AgentLauncher {
    private let locator: ExecutableLocator
    private let baseEnvironment: [String: String]
    private let account: UserAccount?
    /// Read on every launch, so a change in the settings takes effect at the next start (S1).
    private let configuredPath: @Sendable () -> String?

    public init(locator: ExecutableLocator, baseEnvironment: [String: String], account: UserAccount?,
                configuredPath: String? = nil) {
        self.locator = locator
        self.baseEnvironment = baseEnvironment
        self.account = account
        self.configuredPath = { configuredPath }
    }

    /// Like `init(locator:baseEnvironment:account:configuredPath:)`, but the path is read on every launch (S1).
    public init(locator: ExecutableLocator, baseEnvironment: [String: String], account: UserAccount?,
                configuredPathProvider: @escaping @Sendable () -> String?) {
        self.locator = locator
        self.baseEnvironment = baseEnvironment
        self.account = account
        self.configuredPath = configuredPathProvider
    }

    /// The child environment: the allowed keys of `base`, with `PATH` set from `searchPath` and the account's
    /// `HOME` and `SHELL` applied last (`ProcessEnvironment.accountOverrides`).
    public static func environment(base: [String: String], account: UserAccount?, searchPath: [String]) -> [String: String] {
        let overrides = account.map { ProcessEnvironment.accountOverrides($0) } ?? [:]
        return ProcessEnvironment.make(base: base, searchPath: searchPath, overrides: overrides)
    }

    /// Pure: the launch configuration of a request. `--resume` wins if both ids are set, as in `ClaudeLaunch`.
    public static func configuration(
        for request: LaunchRequest,
        executablePath: String,
        environment: [String: String]
    ) -> ProcessLaunchConfiguration {
        ClaudeLaunch.configuration(
            executablePath: executablePath,
            options: ClaudeLaunchOptions(
                project: request.project,
                sessionId: request.newCliSessionId,
                resumeSessionId: request.resumeCliSessionId,
                model: request.model?.rawValue,
                appendSystemPromptFile: request.appendSystemPromptFile
            ),
            environment: environment
        )
    }

    /// Locates `claude`, starts it in the project folder, and wraps it in a `ClaudeSession`.
    /// - Throws: `ExecutableLocatorError` if `claude` cannot be found, `ProcessLaunchError` if the process cannot start.
    public func launch(_ request: LaunchRequest) async throws -> LaunchedSession {
        let location = try await locator.locate("claude", configuredPath: configuredPath())
        let home = account?.homeDirectory ?? baseEnvironment["HOME"] ?? NSHomeDirectory()
        let environment = Self.environment(
            base: baseEnvironment,
            account: account,
            searchPath: ProcessEnvironment.defaultSearchPath(home: home)
        )
        let configuration = Self.configuration(for: request, executablePath: location.path, environment: environment)
        let process = try ChildProcess.launch(configuration)
        let session = ClaudeSession(process: process, resumedSessionId: request.resumeCliSessionId)
        return LaunchedSession(handle: session, usedFallbackShell: location.usedFallbackShell, processID: process.pid)
    }
}
