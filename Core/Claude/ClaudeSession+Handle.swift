import Foundation

/// The store's view of a `ClaudeSession`. An allow always carries the original input (`updatedInput: nil`) and is
/// recorded as decided by the user without a rule.
extension ClaudeSession: AgentSessionHandle {
    public func respond(to requestId: String, with decision: UserDecision) async throws {
        let mapped: ClaudeRequestDecision
        switch decision {
        case .allow:
            mapped = .allow(updatedInput: nil)
        case .deny(let message):
            mapped = .deny(message: message)
        case .answer(let answers):
            mapped = .answer(answers)
        }
        try await respond(to: requestId, with: mapped, decidedBy: .user, ruleId: nil)
    }

    /// Stops the process with the standard policy. `processExited` follows on the event stream.
    public func stopSession() async {
        _ = await stop(.standard)
    }
}
