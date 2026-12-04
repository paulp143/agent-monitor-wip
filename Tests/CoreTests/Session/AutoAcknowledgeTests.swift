import Testing
@testable import AgentMonitorCore

@Suite("AutoAcknowledge")
struct AutoAcknowledgeTests {
    @Test("a visible chat acknowledges turnEnded, error and crashed")
    func visibleAcknowledgesEndings() {
        #expect(shouldAutoAcknowledge(status: .needsYou(.turnEnded), isVisible: true))
        #expect(shouldAutoAcknowledge(status: .needsYou(.error), isVisible: true))
        #expect(shouldAutoAcknowledge(status: .needsYou(.crashed), isVisible: true))
    }

    @Test("permission and question are never acknowledged, even when visible")
    func requestsNeverAcknowledged() {
        #expect(!shouldAutoAcknowledge(status: .needsYou(.permission), isVisible: true))
        #expect(!shouldAutoAcknowledge(status: .needsYou(.question), isVisible: true))
    }

    @Test("an invisible chat is never acknowledged automatically")
    func invisibleNeverAcknowledged() {
        #expect(!shouldAutoAcknowledge(status: .needsYou(.turnEnded), isVisible: false))
        #expect(!shouldAutoAcknowledge(status: .needsYou(.error), isVisible: false))
        #expect(!shouldAutoAcknowledge(status: .needsYou(.crashed), isVisible: false))
    }

    @Test("statuses without a needs-you marker are not acknowledged")
    func otherStatusesNotAcknowledged() {
        for status: SessionStatus in [.starting, .idle, .running, .stopping, .stopped] {
            #expect(!shouldAutoAcknowledge(status: status, isVisible: true))
        }
    }
}
