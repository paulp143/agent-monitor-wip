import Foundation
import Synchronization
import Testing
@testable import AgentMonitorCore

/// A scripted stand-in for a Claude process. The test emits events; no process is started.
final class FakeAgentSession: AgentSessionHandle {
    struct Response: Sendable, Hashable {
        let requestId: String
        let decision: UserDecision
    }

    /// An automatic allow the store asked for.
    struct AutoAllow: Sendable, Hashable {
        let requestId: String
        let ruleId: String
    }

    private struct State {
        var subscribeCount = 0
        var subscribersAtStart: Int?
        var prompts: [String] = []
    var skills: [SkillUse?] = []
    var controls: [ControlOrigin?] = []
    var modelSwitches: [ClaudeModel] = []
    var modelSwitchOutcome: FakeModelSwitch = .reports("claude-x")
        var responses: [Response] = []
        var autoAllows: [AutoAllow] = []
        var interrupts = 0
        var stopCalls = 0
        var sendError: (any Error)?
        var respondError: (any Error)?
        var autoAllowError: (any Error)?
        var autoAllowHangs = false
        /// The auto-allow is held: it waits for `releaseHeldAutoAllow()` and ignores cancellation, like a write that
        /// already reached stdin.
        var autoAllowHeld = false
        var heldReleased = false
        var heldWaiters: [CheckedContinuation<Void, Never>] = []
        var autoAllowCalls = 0
        var autoAllowCancellations = 0
        var exitOnStop = false
    }

    private let state = Mutex(State())
    private let broadcast = Broadcast<AgentEvent>()

    /// Number of `subscribe()` calls made before `start()` was called; -1 if `start()` was never called.
    var subscribersAtStart: Int { state.withLock { $0.subscribersAtStart ?? -1 } }
    var prompts: [String] { state.withLock { $0.prompts } }
    var skills: [SkillUse?] { state.withLock { $0.skills } }
    var controls: [ControlOrigin?] { state.withLock { $0.controls } }
    var modelSwitches: [ClaudeModel] { state.withLock { $0.modelSwitches } }

    /// How the next `setModel` answers: the model the CLI reports, a failure, or no answer at all.
    enum FakeModelSwitch: Sendable {
        case reports(String)
        case fails
        case hangs
    }

    func configureModelSwitch(_ outcome: FakeModelSwitch) {
        state.withLock { $0.modelSwitchOutcome = outcome }
    }

    func setModel(_ model: ClaudeModel) async throws -> String {
        let outcome = state.withLock { state -> FakeModelSwitch in
            state.modelSwitches.append(model)
            return state.modelSwitchOutcome
        }
        switch outcome {
        case .reports(let reported): return reported
        case .fails: throw ClaudeSessionError.modelSwitchFailed
        case .hangs:
            try await Task.sleep(for: .seconds(60))
            throw ClaudeSessionError.modelSwitchFailed
        }
    }
    var responses: [Response] { state.withLock { $0.responses } }
    var autoAllows: [AutoAllow] { state.withLock { $0.autoAllows } }
    var interrupts: Int { state.withLock { $0.interrupts } }
    var stopCalls: Int { state.withLock { $0.stopCalls } }
    /// Calls to `autoAllow`, whether or not they wrote.
    var autoAllowCalls: Int { state.withLock { $0.autoAllowCalls } }
    /// Calls to `autoAllow` that were cancelled while they waited (before any write).
    var autoAllowCancellations: Int { state.withLock { $0.autoAllowCancellations } }

    func configure(sendError: (any Error)? = nil, respondError: (any Error)? = nil, exitOnStop: Bool = false,
                   autoAllowError: (any Error)? = nil, autoAllowHangs: Bool = false, autoAllowHeld: Bool = false) {
        state.withLock {
            $0.sendError = sendError
            $0.respondError = respondError
            $0.exitOnStop = exitOnStop
            $0.autoAllowError = autoAllowError
            $0.autoAllowHangs = autoAllowHangs
            $0.autoAllowHeld = autoAllowHeld
        }
    }

    /// Lets a held auto-allow write and complete.
    func releaseHeldAutoAllow() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.heldReleased = true
            let waiters = state.heldWaiters
            state.heldWaiters = []
            return waiters
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Delivers an event to every subscriber, as the process would.
    func emit(_ event: AgentEvent) {
        broadcast.yield(event)
    }

    func finish() {
        broadcast.finish()
    }

    func subscribe() -> AsyncStream<AgentEvent> {
        state.withLock { $0.subscribeCount += 1 }
        return broadcast.subscribe()
    }

    func start() {
        state.withLock { state in
            if state.subscribersAtStart == nil {
                state.subscribersAtStart = state.subscribeCount
            }
        }
    }

    func send(prompt: String, skill: SkillUse?, control: ControlOrigin?) async throws {
        let error = state.withLock { state -> (any Error)? in
            state.prompts.append(prompt)
            state.skills.append(skill)
            state.controls.append(control)
            return state.sendError
        }
        if let error { throw error }
        // As ClaudeSession does, a skill or control message is published with its label before it is written.
        if skill != nil || control != nil {
            emit(.userMessage(UserMessage(text: prompt, skill: skill, control: control)))
        }
    }

    func respond(to requestId: String, with decision: UserDecision) async throws {
        let error = state.withLock { state -> (any Error)? in
            // Like `ClaudeSession`: a request that was auto-allowed is no longer pending.
            if state.autoAllows.contains(where: { $0.requestId == requestId }) {
                return ClaudeSessionError.requestNotPending(requestId)
            }
            state.responses.append(Response(requestId: requestId, decision: decision))
            return state.respondError
        }
        if let error { throw error }
    }

    /// Like `ClaudeSession`, a successful auto-allow publishes `requestResolved` with `decidedBy: autoRule`. A
    /// cancelled call that hangs writes nothing: the write is recorded only when it happens.
    func autoAllow(_ requestId: String, rule: AutoRule) async throws {
        let (hangs, held) = state.withLock { state -> (Bool, Bool) in
            state.autoAllowCalls += 1
            return (state.autoAllowHangs, state.autoAllowHeld)
        }
        try await withTaskCancellationHandler {
            if hangs {
                // Cancellation ends the wait before the write.
                try await Task.sleep(for: .seconds(60))
            }
            if held {
                await waitForRelease()
            }
        } onCancel: {
            state.withLock { $0.autoAllowCancellations += 1 }
        }
        let error = state.withLock { state -> (any Error)? in
            state.autoAllows.append(AutoAllow(requestId: requestId, ruleId: rule.id))
            return state.autoAllowError
        }
        if let error { throw error }
        broadcast.yield(.requestResolved(RequestResolution(
            requestId: requestId, outcome: .allowed, decidedBy: .autoRule, ruleId: rule.id, ruleSummary: rule.summary
        )))
    }

    /// Suspends until `releaseHeldAutoAllow()`; cancellation does not end the wait.
    private func waitForRelease() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state -> Bool in
                if state.heldReleased { return true }
                state.heldWaiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func interrupt() async throws {
        state.withLock { $0.interrupts += 1 }
    }

    func stopSession() async {
        let exits = state.withLock { state -> Bool in
            state.stopCalls += 1
            return state.exitOnStop
        }
        if exits {
            broadcast.yield(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: .closeStdin)))
            broadcast.finish()
        }
    }
}

/// Hands out `FakeAgentSession`s. A launch can be made to fail once.
final class FakeLauncher: AgentLauncher {
    struct LaunchFailureForTest: Error {}

    /// A launch error whose description is the given text, as the launcher's errors describe themselves.
    struct DescribedLaunchError: Error, CustomStringConvertible {
        let description: String
    }

    private struct State {
        var requests: [LaunchRequest] = []
        var handles: [FakeAgentSession] = []
        var failure: (any Error)?
        var processID: pid_t?
    }

    private let state = Mutex(State())

    var requests: [LaunchRequest] { state.withLock { $0.requests } }
    var handles: [FakeAgentSession] { state.withLock { $0.handles } }

    /// The pid that the next launches report (D17 tests). nil reports no pid.
    var processIDForNextLaunch: pid_t? {
        get { state.withLock { $0.processID } }
        set { state.withLock { $0.processID = newValue } }
    }

    /// The next launch throws `error`.
    func failNextLaunch(with error: any Error = LaunchFailureForTest()) {
        state.withLock { $0.failure = error }
    }

    func launch(_ request: LaunchRequest) async throws -> LaunchedSession {
        let failure = state.withLock { state -> (any Error)? in
            state.requests.append(request)
            defer { state.failure = nil }
            return state.failure
        }
        if let failure {
            throw failure
        }
        let handle = FakeAgentSession()
        let processID = state.withLock { state -> pid_t? in
            state.handles.append(handle)
            return state.processID
        }
        return LaunchedSession(handle: handle, usedFallbackShell: false, processID: processID)
    }
}

/// Holds every launch until `release()` is called, so a test can act while the store is launching.
final class GatedLauncher: AgentLauncher {
    let inner = FakeLauncher()
    private let gate: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (gate, continuation) = AsyncStream<Void>.makeStream()
    }

    func release() {
        continuation.finish()
    }

    func launch(_ request: LaunchRequest) async throws -> LaunchedSession {
        for await _ in gate {}
        return try await inner.launch(request)
    }
}

/// Holds the elements of one stream in a background task. Tests read the snapshot or wait for a condition.
final class StreamCollector<Element: Sendable>: Sendable {
    private final class Store: Sendable {
        let elements = Mutex<[Element]>([])
    }

    private let store = Store()
    private let task: Task<Void, Never>

    init(_ stream: AsyncStream<Element>) {
        let store = self.store
        self.task = Task {
            for await element in stream {
                store.elements.withLock { $0.append(element) }
            }
        }
    }

    var snapshot: [Element] {
        store.elements.withLock { $0 }
    }

    /// Polls until `condition` holds for the elements received so far; fails after 10 seconds.
    func waitUntil(_ condition: ([Element]) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(snapshot) {
            guard ContinuousClock.now < deadline else { throw ProcessTestSupport.Timeout() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func cancel() {
        task.cancel()
    }
}
