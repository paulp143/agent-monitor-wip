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
        if phase == .notRunning {
            switch attention {
            case .crashed: return .needsYou(.crashed)
            case .error: return .needsYou(.error)
            case .turnEnded, nil: return .stopped
            }
        }
        if phase == .stopping { return .stopping }
        if let first = pendingRequests.first {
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
        // Stage 9b.
    }

    public static func reduce(_ events: some Sequence<AgentEvent>, from initial: SessionState = SessionState()) -> SessionState {
        events.reduce(into: initial) { state, event in
            state.apply(event)
        }
    }

    /// Turn and request events. Stage 9b.
    private mutating func applyTurnEvent(_ event: AgentEvent) {}
}
