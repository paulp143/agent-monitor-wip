import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("Transcript")
struct TranscriptTests {
    private func fold(_ events: [AgentEvent]) -> Transcript {
        var transcript = Transcript()
        for event in events {
            transcript.append(AgentEventRecord(timestamp: Date(timeIntervalSince1970: 0), event: event))
        }
        return transcript
    }

    private let call = ToolCall(id: "t1", name: "Bash", input: .object(["command": .string("ls")]))
    private let result = ToolResult(toolCallId: "t1", content: .string("out"), isError: false)
    private let request = PermissionRequest(id: "p1", toolName: "Bash", toolCallId: "t1", input: .object([:]))

    @Test("a tool result pairs with its call")
    func toolResultPairs() {
        let transcript = fold([.toolCall(call), .toolResult(result)])

        #expect(transcript.items.count == 1)
        guard case .tool(_, let paired, let pairedResult) = transcript.items.first else {
            Issue.record("expected one tool item")
            return
        }
        #expect(paired == call)
        #expect(pairedResult == result)
    }

    @Test("a permission and its resolution form one item")
    func permissionWithResolution() {
        let resolution = RequestResolution(requestId: "p1", outcome: .allowed, decidedBy: .user)
        let transcript = fold([.permissionRequest(request), .requestResolved(resolution)])

        #expect(transcript.items.count == 1)
        guard case .permission(_, let shown, let shownResolution, let superseded) = transcript.items.first else {
            Issue.record("expected one permission item")
            return
        }
        #expect(shown == request)
        #expect(shownResolution == resolution)
        #expect(!superseded)
    }

    @Test("stderr lines collapse into one diagnostics item")
    func stderrCollapses() {
        let transcript = fold([
            .stderr(StderrLine(text: "first")),
            .stderr(StderrLine(text: "second")),
        ])

        #expect(transcript.items.count == 1)
        guard case .diagnostics(_, let lines) = transcript.items.first else {
            Issue.record("expected one diagnostics item")
            return
        }
        #expect(lines == ["first", "second"])
    }

    @Test("latestPlan is nil without plan events")
    func noPlanForClaude() {
        let transcript = fold([.assistantText(AssistantText(text: "hi")), .turnEnded(TurnEnd(outcome: .completed))])
        #expect(transcript.latestPlan == nil)
    }

    @Test("latestPlan is the last plan snapshot")
    func latestPlanWins() {
        let first = Plan(entries: [PlanEntry(content: "a", status: .pending)])
        let second = Plan(entries: [PlanEntry(content: "a", status: .completed)])
        #expect(fold([.plan(first), .plan(second)]).latestPlan == second)
    }

    @Test("toolResult after a permission marks it superseded")
    func toolResultSupersedes() {
        let transcript = fold([.permissionRequest(request), .toolResult(result)])

        guard case .permission(_, _, let resolution, let superseded) = transcript.items.first else {
            Issue.record("expected a permission item first")
            return
        }
        #expect(resolution == nil)
        #expect(superseded)
    }

    @Test("item ids are unique and increase")
    func idsIncrease() {
        let transcript = fold([.userMessage(UserMessage(text: "a")), .assistantText(AssistantText(text: "b"))])
        #expect(transcript.items.map(\.id) == [1, 2])
    }

    @Test("each lifecycle event becomes an item with its notice code")
    func lifecycleNoticeCodes() {
        let exit = ProcessExit(termination: .exited(code: 0), stopRequested: false, stopStage: nil)
        let transcript = fold([.processStarted(ProcessStart()), .stopRequested, .processExited(exit)])

        #expect(transcript.items == [
            .lifecycle(id: 1, code: .processStarted),
            .lifecycle(id: 2, code: .stopRequested),
            .lifecycle(id: 3, code: .processExited),
        ])
    }

    @Test("an error item keeps its code: host notices keep their host code, agent errors theirs")
    func errorKeepsCode() {
        let transcript = fold([
            .hostNotice(AgentError(message: "Writing the session log failed.", code: HostNoticeCode.logWriteFailed.rawValue)),
            .agentError(AgentError(message: "Model not found.", code: "model_not_found")),
            .launchFailed(LaunchFailure(message: "Claude could not be started: missing")),
        ])

        #expect(transcript.items == [
            .error(id: 1, message: "Writing the session log failed.", code: "host.logWriteFailed", origin: .host),
            .error(id: 2, message: "Model not found.", code: "model_not_found", origin: .agent),
            .error(id: 3, message: "Claude could not be started: missing", code: HostNoticeCode.launchFailed.rawValue, origin: .host),
        ])
    }

    @Test("a CLI agentError with a host code keeps its CLI text and agent origin; only host notices have host origin")
    func cliHostCodeIsNotAHostNotice() {
        let transcript = fold([
            .agentError(AgentError(message: "CLI text", code: HostNoticeCode.launchFailed.rawValue)),
            .hostNotice(AgentError(message: "Writing the session log failed.", code: HostNoticeCode.logWriteFailed.rawValue)),
        ])

        #expect(transcript.items == [
            .error(id: 1, message: "CLI text", code: "host.launchFailed", origin: .agent),
            .error(id: 2, message: "Writing the session log failed.", code: "host.logWriteFailed", origin: .host),
        ])
    }

    @Test("the host notice codes have stable raw values")
    func hostNoticeCodeRawValues() {
        #expect(HostNoticeCode.allCases.map(\.rawValue) == [
            "host.launchFailed", "host.logWriteFailed", "host.metadataWriteFailed", "host.stdinWriteFailed", "host.logLimitReached",
            "host.unknownModel", "host.autoRuleFailed", "host.instructionsNotApplied", "host.modelSwitchFailed",
            "host.resumedFromControl", "host.ruleEvaluationTimedOut", "host.stdinWriteTimedOut", "host.duplicateRequestId",
        ])
    }

    @Test("the lifecycle notice codes have stable raw values")
    func lifecycleNoticeCodeRawValues() {
        #expect(LifecycleNoticeCode.allCases.map(\.rawValue) == ["processStarted", "stopRequested", "processExited"])
    }

    @Test("a resolution without its request is ignored")
    func resolutionWithoutRequestIgnored() {
        let resolution = RequestResolution(requestId: "p1", outcome: .allowed, decidedBy: .user)
        let transcript = fold([.requestResolved(resolution)])

        #expect(transcript.items.isEmpty)
    }

    @Test("a control message keeps its origin")
    func controlMessageKeepsOrigin() {
        let transcript = fold([.userMessage(UserMessage(text: "run", control: ControlOrigin()))])

        guard case .user(_, _, _, _, let control) = transcript.items.first else {
            Issue.record("expected one user item")
            return
        }
        #expect(control == ControlOrigin())
    }
}
