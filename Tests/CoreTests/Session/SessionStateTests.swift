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
