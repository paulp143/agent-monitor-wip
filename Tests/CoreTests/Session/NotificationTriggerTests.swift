import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("NotificationTrigger")
struct NotificationTriggerTests {
    private let id = SessionID()

    @Test("entering needsYou(permission) fires once")
    func firesOnce() {
        var trigger = NotificationTrigger()

        #expect(trigger.evaluate(id, from: .running, to: .needsYou(.permission), isVisible: false) == .permission)
        #expect(trigger.evaluate(id, from: .needsYou(.permission), to: .needsYou(.permission), isVisible: false) == nil)
    }

    @Test("the same reason twice fires once")
    func sameReasonTwice() {
        var trigger = NotificationTrigger()

        #expect(trigger.evaluate(id, from: .running, to: .needsYou(.turnEnded), isVisible: false) == .turnEnded)
        #expect(trigger.evaluate(id, from: .needsYou(.turnEnded), to: .needsYou(.turnEnded), isVisible: false) == nil)
        #expect(trigger.evaluate(id, from: .needsYou(.turnEnded), to: .needsYou(.turnEnded), isVisible: false) == nil)
    }

    @Test("a changed reason fires again")
    func changedReasonFires() {
        var trigger = NotificationTrigger()

        #expect(trigger.evaluate(id, from: .running, to: .needsYou(.turnEnded), isVisible: false) == .turnEnded)
        #expect(trigger.evaluate(id, from: .needsYou(.turnEnded), to: .needsYou(.error), isVisible: false) == .error)
    }

    @Test("a visible chat suppresses the notification")
    func visibleSuppresses() {
        var trigger = NotificationTrigger()

        #expect(trigger.evaluate(id, from: .running, to: .needsYou(.permission), isVisible: true) == nil)
        // Already seen while visible: leaving the app does not notify for the same reason.
        #expect(trigger.evaluate(id, from: .needsYou(.permission), to: .needsYou(.permission), isVisible: false) == nil)
    }

    @Test("running to idle does not fire")
    func runningToIdleSilent() {
        var trigger = NotificationTrigger()

        #expect(trigger.evaluate(id, from: .running, to: .idle, isVisible: false) == nil)
    }

    @Test("a session that left needsYou fires again when it re-enters")
    func reentryFires() {
        var trigger = NotificationTrigger()

        #expect(trigger.evaluate(id, from: .running, to: .needsYou(.turnEnded), isVisible: false) == .turnEnded)
        #expect(trigger.evaluate(id, from: .needsYou(.turnEnded), to: .idle, isVisible: false) == nil)
        #expect(trigger.evaluate(id, from: .idle, to: .needsYou(.turnEnded), isVisible: false) == .turnEnded)
    }

    @Test("forget clears the remembered reason")
    func forgetClearsReason() {
        var trigger = NotificationTrigger()

        #expect(trigger.evaluate(id, from: .running, to: .needsYou(.turnEnded), isVisible: false) == .turnEnded)
        trigger.forget(id)
        // Without the forget, the remembered reason would suppress this announcement.
        #expect(trigger.evaluate(id, from: nil, to: .needsYou(.turnEnded), isVisible: false) == .turnEnded)
    }
}
