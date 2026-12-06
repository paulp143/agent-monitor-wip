import Foundation

/// A permission request or question that waits for the user.
public struct PendingRequest: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case permission, question
    }

    public let id: String
    public let kind: Kind
    public let toolCallId: String?

    public init(id: String, kind: Kind, toolCallId: String?) {
        self.id = id
        self.kind = kind
        self.toolCallId = toolCallId
    }
}

/// Pure, total reducer of one session (D3, D5). It takes events and derives the `status`.
/// Every event in every order is accepted; there are no preconditions.
public struct SessionState: Sendable, Hashable {
    enum Phase: Sendable, Hashable {
        case launching, alive, stopping, notRunning
    }

    enum Attention: Sendable, Hashable {
        case turnEnded, error, crashed
    }

    var phase: Phase
    var turnActive: Bool
    var attention: Attention?
    public private(set) var pendingRequests: [PendingRequest]
    public private(set) var cliSessionId: String?

    /// A fresh session whose process is about to be launched: status `.starting`.
    public init(cliSessionId: String? = nil) {
        self.phase = .launching
        self.turnActive = false
        self.attention = nil
        self.pendingRequests = []
        self.cliSessionId = cliSessionId
    }

    /// After an app start (D5): `needsYou(.crashed)` and `needsYou(.error)` are kept, every other status becomes `.stopped`.
    public static func restored(status: SessionStatus, cliSessionId: String?) -> SessionState {
        var state = SessionState(cliSessionId: cliSessionId)
        state.phase = .notRunning
        switch status {
        case .needsYou(.crashed): state.attention = .crashed
        case .needsYou(.error): state.attention = .error
        default: state.attention = nil
        }
        return state
    }

    /// The status shown in the list. Derived in this order: notRunning, stopping, pending requests,
    /// error, turn ended, running, starting, idle.
    public var status: SessionStatus {
        status(ignoring: [])
    }

    /// The status with the pending requests whose ids are in `ids` left out. The app uses it for an automatic allow that
    /// is being answered, so that no "needs you" appears for it (D15). Nothing else changes.
    public func status(ignoring ids: Set<String>) -> SessionStatus {
        if phase == .notRunning {
            switch attention {
            case .crashed: return .needsYou(.crashed)
            case .error: return .needsYou(.error)
            case .turnEnded, nil: return .stopped
            }
        }
        if phase == .stopping { return .stopping }
        if let first = pendingRequests.first(where: { !ids.contains($0.id) }) {
            return .needsYou(first.kind == .question ? .question : .permission)
        }
        if attention == .error { return .needsYou(.error) }
        if attention == .turnEnded { return .needsYou(.turnEnded) }
        if turnActive { return .running }
        if phase == .launching { return .starting }
        return .idle
    }

    public mutating func apply(_ event: AgentEvent) {
        switch event {
        case .processStarted:
            phase = .launching
            attention = nil
            pendingRequests = []
            turnActive = false
        case .sessionInfo(let info):
            if let sessionId = info.sessionId {
                cliSessionId = sessionId
            }
            if phase == .launching {
                phase = .alive
            }
        case .modelChanged:
            // A model switch does not change the status (S8).
            break
        case .stopRequested:
            if phase != .notRunning {
                phase = .stopping
            }
        case .processExited(let exit):
            phase = .notRunning
            turnActive = false
            pendingRequests = []
            attention = exit.isUnexpected ? .crashed : nil
        case .launchFailed:
            phase = .notRunning
            turnActive = false
            pendingRequests = []
            attention = .error
        case .userMessage(let message):
            // Pulled forward from stage 9b: the 9a test "processStarted + userMessage -> running" needs it.
            guard !message.isSynthetic, phase != .notRunning else { return }
            if phase == .launching { phase = .alive }
            turnActive = true
            if attention == .turnEnded || attention == .error { attention = nil }
        default:
            applyTurnEvent(event)
        }
    }

    /// The user has seen the session. Clears turn end, error and crash, but never pending requests.
    /// Then alive becomes idle and notRunning becomes stopped (see `status`).
    public mutating func acknowledge() {
        guard pendingRequests.isEmpty else { return }
        attention = nil
    }

    public static func reduce(_ events: some Sequence<AgentEvent>, from initial: SessionState = SessionState()) -> SessionState {
        events.reduce(into: initial) { state, event in
            state.apply(event)
        }
    }

    /// Turn and request events.
    private mutating func applyTurnEvent(_ event: AgentEvent) {
        switch event {
        case .assistantText, .thinking, .toolCall, .plan:
            markTurnActive()
        case .toolResult(let result):
            markTurnActive()
            pendingRequests.removeAll { $0.toolCallId == result.toolCallId }
        case .permissionRequest(let request):
            addRequest(PendingRequest(id: request.id, kind: .permission, toolCallId: request.toolCallId))
        case .question(let question):
            addRequest(PendingRequest(id: question.id, kind: .question, toolCallId: question.toolCallId))
        case .requestResolved(let resolution):
            pendingRequests.removeAll { $0.id == resolution.requestId }
        case .turnEnded(let end):
            guard phase != .notRunning else { return }
            turnActive = false
            pendingRequests = []
            // A normal end never replaces an error: the error stays until acknowledge or a new user message (D12, refines D3).
            if end.outcome == .failed {
                attention = .error
            } else if attention != .error {
                attention = .turnEnded
            }
        case .agentError, .hostNotice:
            // A hostNotice reaches apply only from ClaudeSession; the store's own warnings bypass the reducer.
            guard phase != .notRunning else { return }
            attention = .error
        default:
            break
        }
    }

    /// Output of a running turn. A stopping session stays stopping.
    private mutating func markTurnActive() {
        guard phase != .notRunning else { return }
        if phase == .launching { phase = .alive }
        turnActive = true
        if attention == .turnEnded { attention = nil }
    }

    /// Adds a request; a repeated id is ignored.
    private mutating func addRequest(_ request: PendingRequest) {
        guard phase != .notRunning else { return }
        if phase == .launching { phase = .alive }
        turnActive = true
        if !pendingRequests.contains(where: { $0.id == request.id }) {
            pendingRequests.append(request)
        }
    }
}
