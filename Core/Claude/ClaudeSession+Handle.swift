import Foundation

/// The store's view of a `ClaudeSession`. An allow always carries the original input (`updatedInput: nil`) and is
/// recorded as decided by the user without a rule.
extension ClaudeSession: AgentSessionHandle {
    public func setModel(_ model: ClaudeModel) async throws -> String {
        try await setModel(model, timeout: .seconds(10))
    }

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

    /// The D15 auto-allow: an allow with the original input, logged as `decidedBy: autoRule` with the rule id and its
    /// summary. A question id throws `decisionDoesNotFit` and writes nothing. Cancelling the call while the write is
    /// still queued means nothing is written and the call throws `cancelled`; a write already on its way is completed.
    public func autoAllow(_ requestId: String, rule: AutoRule) async throws {
        let gate = WriteGate()
        try await withTaskCancellationHandler {
            try await respond(to: requestId, with: .allow(updatedInput: nil), decidedBy: .autoRule,
                              ruleId: rule.id, ruleSummary: rule.summary, gate: gate)
        } onCancel: {
            gate.cancel()
        }
    }

    /// Stops the process with the standard policy. `processExited` follows on the event stream.
    public func stopSession() async {
        _ = await stop(.standard)
    }
}
