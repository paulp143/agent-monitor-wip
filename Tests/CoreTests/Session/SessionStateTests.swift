import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("SessionState: lifecycle")
struct SessionStateLifecycleTests {
    private let launched = AgentEvent.processStarted(ProcessStart())

    @Test("a new session is starting")
    func newSessionIsStarting() {
        #expect(SessionState().status == .starting)
    }

    @Test("processStarted and a user message make the session running")
    func startedThenUserMessage() {
        let state = SessionState.reduce([launched, .sessionInfo(SessionInfo(sessionId: "s1")), .userMessage(UserMessage(text: "hi"))])
        #expect(state.status == .running)
    }

    @Test("stopRequested is stopping, and an exit after a requested stop is stopped")
    func requestedStop() {
        var state = SessionState.reduce([launched])
        state.apply(.stopRequested)
        #expect(state.status == .stopping)
        state.apply(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: .closeStdin)))
        #expect(state.status == .stopped)
    }

    @Test("a signal exit without a stop request is a crash")
    func signalExitIsCrash() {
        let state = SessionState.reduce([launched, .processExited(ProcessExit(termination: .signaled(signal: 9), stopRequested: false, stopStage: nil))])
        #expect(state.status == .needsYou(.crashed))
    }

    @Test("exit code 0 without a stop request is still a crash")
    func zeroExitIsCrash() {
        let state = SessionState.reduce([launched, .processExited(ProcessExit(termination: .exited(code: 0), stopRequested: false, stopStage: nil))])
        #expect(state.status == .needsYou(.crashed))
    }

    @Test("a failed launch needs the user with an error")
    func launchFailureNeedsUser() {
        let state = SessionState.reduce([.launchFailed(LaunchFailure(message: "m"))])
        #expect(state.status == .needsYou(.error))
    }

    @Test("restored sessions are stopped, except crashed and error, which stay")
    func restoredStatuses() {
        #expect(SessionState.restored(status: .running, cliSessionId: nil).status == .stopped)
        #expect(SessionState.restored(status: .idle, cliSessionId: nil).status == .stopped)
        #expect(SessionState.restored(status: .stopping, cliSessionId: nil).status == .stopped)
        #expect(SessionState.restored(status: .needsYou(.permission), cliSessionId: nil).status == .stopped)
        #expect(SessionState.restored(status: .needsYou(.crashed), cliSessionId: nil).status == .needsYou(.crashed))
        #expect(SessionState.restored(status: .needsYou(.error), cliSessionId: nil).status == .needsYou(.error))
    }

    @Test("a restored session that starts again is starting")
    func restoredThenStarted() {
        let state = SessionState.reduce([launched], from: .restored(status: .stopped, cliSessionId: "c1"))
        #expect(state.status == .starting)
    }

    @Test("events after processExited change nothing")
    func eventsAfterExitAreIgnored() {
        let exit = AgentEvent.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: .closeStdin))
        let state = SessionState.reduce([launched, exit, .assistantText(AssistantText(text: "late")), .turnEnded(TurnEnd(outcome: .failed))])
        #expect(state.status == .stopped)
    }

    @Test("sessionInfo sets the CLI session id, and a later nil does not overwrite it")
    func sessionIdIsKept() {
        var state = SessionState.reduce([launched, .sessionInfo(SessionInfo(sessionId: "s1"))])
        #expect(state.cliSessionId == "s1")
        state.apply(.sessionInfo(SessionInfo(sessionId: nil)))
        #expect(state.cliSessionId == "s1")
    }
}

@Suite("SessionState: turns and requests")
struct SessionStateTurnTests {
    private let launched = AgentEvent.processStarted(ProcessStart())
    private let started = [AgentEvent.processStarted(ProcessStart()), .userMessage(UserMessage(text: "go"))]

    private func permission(_ id: String, tool: String = "t1") -> AgentEvent {
        .permissionRequest(PermissionRequest(id: id, toolName: "Bash", toolCallId: tool, input: ["command": "ls"]))
    }

    private func question(_ id: String) -> AgentEvent {
        .question(UserQuestion(id: id, toolCallId: "tq", questions: [Question(text: "Which?")]))
    }

    private func turnEnd(_ outcome: TurnOutcome) -> AgentEvent {
        .turnEnded(TurnEnd(outcome: outcome))
    }

    @Test("a completed turn needs the user until acknowledged, then it is idle")
    func completedTurn() {
        var state = SessionState.reduce(started + [.assistantText(AssistantText(text: "done")), turnEnd(.completed)])
        #expect(state.status == .needsYou(.turnEnded))
        state.acknowledge()
        #expect(state.status == .idle)
        state.apply(.userMessage(UserMessage(text: "again")))
        #expect(state.status == .running)
    }

    @Test("repeated session info per turn does not change the state")
    func sessionInfoPerTurnIsIdempotent() {
        let first = SessionState.reduce(started + [.sessionInfo(SessionInfo(sessionId: "s1")), turnEnd(.completed)])
        let second = SessionState.reduce(
            [.sessionInfo(SessionInfo(sessionId: "s1")), .userMessage(UserMessage(text: "next")), turnEnd(.completed)],
            from: first
        )
        #expect(second.status == .needsYou(.turnEnded))
        #expect(second.cliSessionId == "s1")
        #expect(second.pendingRequests.isEmpty)
    }

    @Test("a permission request needs the user, and resolving it returns to running")
    func permissionRoundTrip() {
        var state = SessionState.reduce(started + [permission("r1")])
        #expect(state.status == .needsYou(.permission))
        state.apply(.requestResolved(RequestResolution(requestId: "r1", outcome: .allowed, decidedBy: .user)))
        #expect(state.status == .running)
    }

    @Test("a question needs the user")
    func questionNeedsUser() {
        let state = SessionState.reduce(started + [question("q1")])
        #expect(state.status == .needsYou(.question))
    }

    @Test("with a question and a permission open, the question is shown first, then the permission")
    func questionBeforePermission() {
        var state = SessionState.reduce(started + [question("q1"), permission("r1", tool: "t2")])
        #expect(state.status == .needsYou(.question))
        state.apply(.requestResolved(RequestResolution(requestId: "q1", outcome: .answered, decidedBy: .user, answers: ["Which?": "A"])))
        #expect(state.status == .needsYou(.permission))
    }

    @Test("a tool result with the matching tool call id resolves the request")
    func toolResultResolvesRequest() {
        let state = SessionState.reduce(started + [permission("r1", tool: "t1"), .toolResult(ToolResult(toolCallId: "t1", content: "ok", isError: false))])
        #expect(state.pendingRequests.isEmpty)
        #expect(state.status == .running)
    }

    @Test("acknowledge does not clear an open request")
    func acknowledgeKeepsRequest() {
        var state = SessionState.reduce(started + [permission("r1")])
        state.acknowledge()
        #expect(state.status == .needsYou(.permission))
        #expect(state.pendingRequests.count == 1)
    }

    @Test("a failed launch clears open requests, so acknowledge removes the error marker")
    func launchFailureClearsRequests() {
        var state = SessionState.reduce([launched, permission("r1"), .launchFailed(LaunchFailure(message: "m"))])
        #expect(state.pendingRequests.isEmpty)
        state.acknowledge()
        #expect(state.status == .stopped)
    }

    @Test("a turn end clears open requests")
    func turnEndClearsRequests() {
        let state = SessionState.reduce(started + [permission("r1"), turnEnd(.completed)])
        #expect(state.pendingRequests.isEmpty)
        #expect(state.status == .needsYou(.turnEnded))
    }

    @Test("a repeated request id is ignored")
    func duplicateRequestIgnored() {
        let state = SessionState.reduce(started + [permission("r1"), permission("r1")])
        #expect(state.pendingRequests.count == 1)
    }

    @Test("a failed turn needs the user with an error, which survives output and clears on a new message")
    func failedTurnErrorModel() {
        var state = SessionState.reduce(started + [.agentError(AgentError(message: "model missing", code: "model_not_found")), turnEnd(.failed)])
        #expect(state.status == .needsYou(.error))
        state.apply(.assistantText(AssistantText(text: "still here")))
        #expect(state.status == .needsYou(.error))
        state.apply(.userMessage(UserMessage(text: "retry")))
        #expect(state.status == .running)
    }

    @Test("an error survives a completed turn end (refines D3, D12)")
    func errorSurvivesCompletedTurnEnd() {
        let state = SessionState.reduce(started + [.agentError(AgentError(message: "boom")), turnEnd(.completed)])
        #expect(state.status == .needsYou(.error))
    }

    @Test("an error survives an interrupted turn end (refines D3, D12)")
    func errorSurvivesInterruptedTurnEnd() {
        let state = SessionState.reduce(started + [.agentError(AgentError(message: "boom")), turnEnd(.interrupted)])
        #expect(state.status == .needsYou(.error))
    }

    @Test("a failed turn end keeps the error (refines D3, D12)")
    func errorSurvivesFailedTurnEnd() {
        let state = SessionState.reduce(started + [.agentError(AgentError(message: "boom")), turnEnd(.failed)])
        #expect(state.status == .needsYou(.error))
    }

    @Test("acknowledge clears an error that survived a completed turn end")
    func acknowledgeClearsErrorAfterCompletedTurnEnd() {
        var state = SessionState.reduce(started + [.agentError(AgentError(message: "boom")), turnEnd(.completed)])
        state.acknowledge()
        #expect(state.status == .idle)
    }

    @Test("a user message clears an error that survived a completed turn end")
    func userMessageClearsErrorAfterCompletedTurnEnd() {
        var state = SessionState.reduce(started + [.agentError(AgentError(message: "boom")), turnEnd(.completed)])
        state.apply(.userMessage(UserMessage(text: "retry")))
        #expect(state.status == .running)
    }

    @Test("a cancelled turn counts as a turn end, not as an error")
    func cancelledTurn() {
        let state = SessionState.reduce(started + [turnEnd(.interrupted)])
        #expect(state.status == .needsYou(.turnEnded))
    }

    @Test("a synthetic user message changes nothing")
    func syntheticMessageIgnored() {
        var state = SessionState.reduce(started + [turnEnd(.completed)])
        let before = state
        state.apply(.userMessage(UserMessage(text: "[interrupt]", isSynthetic: true)))
        #expect(state == before)
    }

    @Test("rate limits, stderr and unknown events change nothing")
    func inertEvents() {
        var state = SessionState.reduce(started)
        let before = state
        state.apply(.rateLimit(RateLimitStatus(status: "allowed")))
        state.apply(.stderr(StderrLine(text: "warning")))
        state.apply(.unknown(UnknownEvent(agentKind: .claude, type: "system/status", raw: ["x": 1])))
        #expect(state == before)
    }

    @Test("output after a turn end without a user message is running again")
    func outputAfterTurnEnd() {
        let state = SessionState.reduce(started + [turnEnd(.completed), .thinking(Thinking(text: ""))])
        #expect(state.status == .running)
    }

    @Test("acknowledge after a turn end gives idle")
    func acknowledgeGivesIdle() {
        var state = SessionState.reduce([launched])
        state.apply(.sessionInfo(SessionInfo(sessionId: "s1")))
        state.apply(.userMessage(UserMessage(text: "go")))
        state.apply(turnEnd(.completed))
        state.acknowledge()
        #expect(state.status == .idle)
    }

    @Test("acknowledge after a failed turn gives idle (D12)")
    func acknowledgeFailedTurnGivesIdle() {
        var state = SessionState.reduce(started + [.agentError(AgentError(message: "boom")), turnEnd(.failed)])
        #expect(state.status == .needsYou(.error))
        state.acknowledge()
        #expect(state.status == .idle)
    }

    @Test("acknowledge after a failed launch is not needs-you (D12)")
    func acknowledgeFailedLaunchIsNotNeedsYou() {
        var state = SessionState.reduce([launched, .launchFailed(LaunchFailure(message: "m"))])
        #expect(state.status == .needsYou(.error))
        state.acknowledge()
        #expect(state.status == .stopped)
    }

    @Test("acknowledge does not clear an open question (D12)")
    func acknowledgeKeepsQuestion() {
        var state = SessionState.reduce(started + [question("q1")])
        state.acknowledge()
        #expect(state.status == .needsYou(.question))
        #expect(state.pendingRequests.count == 1)
    }

    @Test("acknowledge clears a crash of a stopped session, which becomes stopped")
    func acknowledgeClearsCrash() {
        var state = SessionState.restored(status: .needsYou(.crashed), cliSessionId: nil)
        #expect(state.status == .needsYou(.crashed))
        state.acknowledge()
        #expect(state.status == .stopped)
    }

    @Test("output while the app is stopping keeps the status stopping")
    func outputWhileStopping() {
        let state = SessionState.reduce(started + [.stopRequested, .assistantText(AssistantText(text: "bye"))])
        #expect(state.status == .stopping)
    }

    @Test("an ignored pending permission does not give needsYou")
    func ignoredPermissionIsNotNeedsYou() {
        let state = SessionState.reduce(started + [permission("p1")])
        #expect(state.status == .needsYou(.permission))
        #expect(state.status(ignoring: ["p1"]) == .running)
        #expect(state.status(ignoring: ["other"]) == .needsYou(.permission))
    }
}

@Suite("SessionState: duplicate request id")
struct SessionStateDuplicateRequestTests {
    @Test("a duplicate request id after the resolution needs the user")
    func aDuplicateRequestNoticeAfterTheResolutionNeedsTheUser() {
        let request = PermissionRequest(id: "p1", toolName: "Bash", toolCallId: "t-p1", input: ["command": .string("ls")])
        let notice = AgentEvent.hostNotice(AgentError(
            message: "Claude repeated a request id. The repeated request is not shown.",
            code: HostNoticeCode.duplicateRequestId.rawValue))
        let state = SessionState.reduce([
            .processStarted(ProcessStart()),
            .sessionInfo(SessionInfo(sessionId: "s1")),
            .permissionRequest(request),
            .requestResolved(RequestResolution(requestId: "p1", outcome: .allowed, decidedBy: .user)),
            notice,
        ])
        #expect(state.status == .needsYou(.error))
    }
}
