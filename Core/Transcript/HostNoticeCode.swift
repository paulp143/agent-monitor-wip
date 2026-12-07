import Foundation

/// Stable code of a warning or failure the host (`SessionStore`) publishes, carried in `AgentError.code` or in a
/// transcript `error` item. The App maps each code to its UI text; Core carries no UI text.
/// The raw values are persisted-stable: do not rename them.
public enum HostNoticeCode: String, Sendable, Hashable, CaseIterable {
    /// The agent process could not be started (`launchFailed`).
    case launchFailed = "host.launchFailed"
    /// A record could not be appended to the session log.
    case logWriteFailed = "host.logWriteFailed"
    /// The session metadata could not be written.
    case metadataWriteFailed = "host.metadataWriteFailed"
    /// The prompt could not be written to the agent's stdin (published by `ClaudeSession`).
    case stdinWriteFailed = "host.stdinWriteFailed"
    /// The session log reached its size limit. Logged once, as the last record of the log (S6).
    case logLimitReached = "host.logLimitReached"
    /// The stored model of a session is not known to this version; the CLI default is used (S6).
    case unknownModel = "host.unknownModel"
    /// An automatic allow (D15) failed or timed out; the request is back with the user. Published, not logged (S7).
    case autoRuleFailed = "host.autoRuleFailed"
    /// The project instructions of a resumed session could not be passed: the prompt file is missing and the
    /// recomposed text does not have the approved digest, or the file cannot be written (S8, D16).
    case instructionsNotApplied = "host.instructionsNotApplied"
    /// The model of a running session could not be switched; the session keeps its model (S8).
    case modelSwitchFailed = "host.modelSwitchFailed"
    /// A control-channel message resumed a stopped session; the notice is logged before the message (D17).
    case resumedFromControl = "host.resumedFromControl"
    /// The rule check did not finish in time; the request asks the user (B3). Published, not logged.
    case ruleEvaluationTimedOut = "host.ruleEvaluationTimedOut"
    /// Claude did not read its input in time; the session stops itself (B4). Logged.
    case stdinWriteTimedOut = "host.stdinWriteTimedOut"
    /// Claude repeated a request id; the repeat is not shown (B5). Logged.
    case duplicateRequestId = "host.duplicateRequestId"
}
