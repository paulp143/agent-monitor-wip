import Foundation

/// What the user decides for a pending request. There is no allow with a changed input: `updatedInput` is
/// unrepresentable in S5 and comes with S7, together with the rule check on the new input. An allow therefore
/// always sends the original input.
public enum UserDecision: Sendable, Hashable {
    case allow
    case deny(message: String)
    case answer([String: String])
}

/// One running agent session, as the store sees it. Implemented by `ClaudeSession` (`ClaudeSession+Handle.swift`).
public protocol AgentSessionHandle: Sendable {
    /// A stream of the events from now on. Subscribe before `start()`.
    func subscribe() -> AsyncStream<AgentEvent>
    func start()
    /// `skill` labels the message in the log (S8); `control` marks a message from the control channel (D17). The text is
    /// sent as it is in both cases.
    func send(prompt: String, skill: SkillUse?, control: ControlOrigin?) async throws
    func respond(to requestId: String, with decision: UserDecision) async throws
    /// Answers a permission request with an allow that the app takes on `rule` (D15). Only the session store calls it,
    /// after the blocklist check. The input is the original input; the resolution is logged as `decidedBy: autoRule`.
    func autoAllow(_ requestId: String, rule: AutoRule) async throws
    func interrupt() async throws
    /// Switches the model of the live process and returns the model id the CLI reports (S8). Throws if the CLI does
    /// not confirm the switch in time.
    func setModel(_ model: ClaudeModel) async throws -> String
    /// Named `stopSession`, not `stop`: `ClaudeSession.stop(_:) -> ProcessExit` already exists and would collide.
    func stopSession() async
}

extension AgentSessionHandle {
    /// A prompt without a skill label and without a control origin.
    func send(prompt: String) async throws {
        try await send(prompt: prompt, skill: nil, control: nil)
    }

    /// A prompt with a skill label, not from the control channel.
    func send(prompt: String, skill: SkillUse?) async throws {
        try await send(prompt: prompt, skill: skill, control: nil)
    }
}

/// What a launch starts. Exactly one of the two ids is set: `newCliSessionId` gives `--session-id`,
/// `resumeCliSessionId` gives `--resume`.
public struct LaunchRequest: Sendable, Hashable {
    public var project: Project
    public var newCliSessionId: String?
    public var resumeCliSessionId: String?
    /// The model for `--model`; nil leaves the CLI default.
    public var model: ClaudeModel?
    /// The app-written prompt file for `--append-system-prompt-file` (D16); nil adds no flag.
    public var appendSystemPromptFile: String?

    public init(project: Project, newCliSessionId: String? = nil, resumeCliSessionId: String? = nil,
                model: ClaudeModel? = nil, appendSystemPromptFile: String? = nil) {
        self.project = project
        self.newCliSessionId = newCliSessionId
        self.resumeCliSessionId = resumeCliSessionId
        self.model = model
        self.appendSystemPromptFile = appendSystemPromptFile
    }
}

/// A started session. `usedFallbackShell` is true when the login shell was not allowed and `/bin/zsh` was used (D11).
public struct LaunchedSession: Sendable {
    public let handle: any AgentSessionHandle
    public let usedFallbackShell: Bool
    /// The pid of the started process, when the launcher knows it (D17: session lookup for the control channel).
    public let processID: pid_t?

    public init(handle: any AgentSessionHandle, usedFallbackShell: Bool, processID: pid_t? = nil) {
        self.handle = handle
        self.usedFallbackShell = usedFallbackShell
        self.processID = processID
    }
}

/// Starts an agent session for a request.
public protocol AgentLauncher: Sendable {
    func launch(_ request: LaunchRequest) async throws -> LaunchedSession
}
