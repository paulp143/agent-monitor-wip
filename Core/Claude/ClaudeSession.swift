import Foundation
import Synchronization

/// Error of a `ClaudeSession` call.
public enum ClaudeSessionError: Error, Sendable, Hashable {
    /// stdin is closed: the process has exited or is being stopped.
    case stdinClosed
    /// `write(2)` failed with this error number.
    case writeFailed(errno: Int32)
    /// No pending request has this id, or it is already being answered.
    case requestNotPending(String)
    /// The decision does not fit the request: an answer for a permission request, an allow for a question, or an
    /// updated input that is not a JSON object.
    case decisionDoesNotFit(String)
    /// A line could not be encoded.
    case encodingFailed
    /// The automatic allow was cancelled while it was still queued. Nothing was written, and the request is still
    /// pending (S7, D15).
    case cancelled
    /// The CLI did not confirm a model switch (`set_model`) in time, or refused it (S8).
    case modelSwitchFailed
}

/// Decides whether a queued auto-allow may still be written (S7, D15). Cancelling while the job is queued means it
/// is never written; once the sender has claimed it, the write is on its way and cancelling changes nothing.
final class WriteGate: Sendable {
    private enum Phase {
        case queued, claimed, cancelled
    }

    private let phase = Mutex(Phase.queued)

    /// Called by the sender before the write. `false` if the job was cancelled while queued; it must not be written.
    func claim() -> Bool {
        phase.withLock { phase -> Bool in
            guard phase == .queued else { return false }
            phase = .claimed
            return true
        }
    }

    /// Called on cancellation. `true` if the job was still queued, so it will never be written.
    @discardableResult
    func cancel() -> Bool {
        phase.withLock { phase -> Bool in
            guard phase == .queued else { return false }
            phase = .cancelled
            return true
        }
    }
}

/// One Claude Code process in stream-json mode. The session is the only reader of its stdout and stderr, the
/// serial writer of its stdin, and the source of the `AgentEvent`s of the session.
///
/// Callers subscribe first, then call `start()`, so that no subscriber misses `processStarted` or early output.
/// `send(prompt:)`, `interrupt()`, `stop(_:)` and `waitUntilFinished()` start the session if it is not started yet. The session publishes `processExited`
/// last, after every pending request was resolved as cancelled, and then finishes all subscriber streams.
/// Stdin stays open while a request is pending; only `stop(_:)` closes it.
public final class ClaudeSession: Sendable {
    /// One line for the sender, with the callback that reports the write result to the caller.
    private struct Job: Sendable {
        let line: String
        /// Set for an automatic allow: a job cancelled while queued is skipped and reports `cancelled`.
        let gate: WriteGate?
        let completion: @Sendable (Result<Void, ClaudeSessionError>) -> Void

        init(line: String, gate: WriteGate? = nil, completion: @escaping @Sendable (Result<Void, ClaudeSessionError>) -> Void) {
            self.line = line
            self.gate = gate
            self.completion = completion
        }
    }

    private struct State {
        var mapper = ClaudeEventMapper()
        /// Request ids whose response is queued or being written. A second response for one id is refused.
        var inFlight: Set<String> = []
var modelSwitchCount = 0
/// Model switches waiting for the CLI's `control_response`, by request id. Removed before they are resumed.
var pendingModelSwitches: [String: CheckedContinuation<Result<String, ClaudeSessionError>, Never>] = [:]
        var stderrLinesConsumed = 0
        var interruptCount = 0
        var started = false
        var stopPublished = false
        var finished = false
        var finishWaiters: [CheckedContinuation<Void, Never>] = []
        /// Set once the stdin watchdog has fired: the notice is published once, and the session stops itself (B4).
        var stdinStalled = false
    }

    private let process: ChildProcess
    private let resumedSessionId: String?
    private let events = Broadcast<AgentEvent>()
    private let jobStream: AsyncStream<Job>
    private let jobs: AsyncStream<Job>.Continuation
    private let state = Mutex(State())
    /// Test seam: awaited by the sender after each write, before the job's result is reported.
    private let afterWrite: @Sendable () async -> Void
    /// How long one stdin write may take before the session is reported and stopped (B4).
    private let stdinWriteTimeout: Duration
    /// The stop policy used when a stdin write stalls (B4).
    private let stallStopPolicy: StopPolicy

    /// The limit for one stdin write: a child that does not read its input within it is stopped (B4).
    public static let defaultStdinWriteTimeout: Duration = .seconds(10)

    /// Stores the state only: starts no task and emits nothing.
    public convenience init(process: ChildProcess, resumedSessionId: String?) {
        self.init(process: process, resumedSessionId: resumedSessionId, afterWrite: {})
    }

    /// Internal seam for tests: `afterWrite` runs in the sender between the process write and the job completion.
    convenience init(process: ChildProcess, resumedSessionId: String?, afterWrite: @escaping @Sendable () async -> Void,
                     stdinWriteTimeout: Duration = ClaudeSession.defaultStdinWriteTimeout,
                     stallStopPolicy: StopPolicy = .standard) {
        self.init(designatedProcess: process, resumedSessionId: resumedSessionId, afterWrite: afterWrite,
                  stdinWriteTimeout: stdinWriteTimeout, stallStopPolicy: stallStopPolicy)
    }

    private init(designatedProcess process: ChildProcess, resumedSessionId: String?,
                 afterWrite: @escaping @Sendable () async -> Void,
                 stdinWriteTimeout: Duration, stallStopPolicy: StopPolicy) {
        self.process = process
        self.resumedSessionId = resumedSessionId
        self.afterWrite = afterWrite
        self.stdinWriteTimeout = stdinWriteTimeout
        self.stallStopPolicy = stallStopPolicy
        let (stream, continuation) = AsyncStream<Job>.makeStream(bufferingPolicy: .unbounded)
        self.jobStream = stream
        self.jobs = continuation
    }

    /// A stream of the events from now on. Subscribe before `start()`.
    public func subscribe() -> AsyncStream<AgentEvent> {
        events.subscribe()
    }

    /// Emits `processStarted`, then starts reading stdout and stderr and writing stdin. A second call does nothing.
    /// `stop(_:)` calls this too, so that a session that was never started still ends.
    public func start() {
        let begin = state.withLock { state -> Bool in
            guard !state.started else { return false }
            state.started = true
            return true
        }
        guard begin else { return }
        events.yield(.processStarted(ProcessStart(resumedSessionId: resumedSessionId)))
        let sender = Task { await self.runSender() }
        Task { await self.runLifecycle(sender: sender) }
    }

    /// Sends a user prompt. Starts the session if it is not started yet, so `processStarted` precedes the
    /// `userMessage`, which is published before the write and therefore precedes Claude's output.
    /// - Throws: `ClaudeSessionError.stdinClosed` or `.writeFailed` if the write fails; a `hostNotice` is published too.
    public func send(prompt: String, skill: SkillUse? = nil, control: ControlOrigin? = nil) async throws(ClaudeSessionError) {
        start()
        let line: String
        do {
            line = try ClaudeInput.userMessage(prompt).line()
        } catch {
            throw .encodingFailed
        }
        state.withLock { $0.mapper.noteUserPrompt() }
        events.yield(.userMessage(UserMessage(text: prompt, skill: skill, control: control)))
        if case .failure(let error) = await write(line) {
            events.yield(.hostNotice(AgentError(message: "Writing the prompt to Claude failed.", code: HostNoticeCode.stdinWriteFailed.rawValue)))
            throw error
        }
    }

    /// Answers a pending permission request or question. A request is answered once: a second call for the same id
    /// throws `requestNotPending` and writes nothing. A failed write keeps the request pending.
    /// Internal (D15): the only callers are the user's card actions (`decidedBy: .user`) and `autoAllow`.
    /// - Throws: `requestNotPending`, `decisionDoesNotFit`, `encodingFailed`, `stdinClosed` or `writeFailed`.
    func respond(
        to requestId: String,
        with decision: ClaudeRequestDecision,
        decidedBy: ResolutionSource,
        ruleId: String?,
        ruleSummary: RuleSummary? = nil,
        gate: WriteGate? = nil
    ) async throws(ClaudeSessionError) {
        let result: Result<Void, ClaudeSessionError> = await withCheckedContinuation { continuation in
            // Checks, the in-flight mark and the enqueue happen under one lock, so a concurrent second call fails.
            let early = state.withLock { state -> Result<Void, ClaudeSessionError>? in
                guard let pending = state.mapper.pendingRequests[requestId], !state.inFlight.contains(requestId) else {
                    return .failure(.requestNotPending(requestId))
                }
                let line: String
                do throws(ClaudeSessionError) {
                    line = try Self.responseLine(requestId: requestId, pending: pending, decision: decision)
                } catch {
                    return .failure(error)
                }
                state.inFlight.insert(requestId)
                let job = Job(line: line, gate: gate) { [self] result in
                    self.finishResponse(requestId, decision: decision, decidedBy: decidedBy, ruleId: ruleId,
                                        ruleSummary: ruleSummary, result: result)
                    continuation.resume(returning: result)
                }
                guard enqueue(job) else {
                    state.inFlight.remove(requestId)
                    return .failure(.stdinClosed)
                }
                return nil
            }
            if let early {
                continuation.resume(returning: early)
            }
        }
        try result.get()
    }

    /// Sends an interrupt request. Starts the session if it is not started yet, because the write waits for the
    /// sender. The interrupt flag is set before the line is queued, so the `result` Claude writes for the cancelled
    /// turn is `interrupted`.
    public func interrupt() async throws(ClaudeSessionError) {
        start()
        let requestId = state.withLock { state -> String in
            state.interruptCount += 1
            state.mapper.noteInterruptRequested()
            return "amw-int-\(state.interruptCount)"
        }
        let line: String
        do {
            line = try ClaudeInput.interrupt(requestId: requestId).line()
        } catch {
            throw .encodingFailed
        }
        if case .failure(let error) = await write(line) {
            state.withLock { state in
                // A stop keeps its flag: it was set before the child was signalled.
                if !state.stopPublished {
                    state.mapper.noteInterruptAborted()
                }
            }
            throw error
        }
    }

    /// Stops the process (stdin closed, then SIGINT, SIGTERM, SIGKILL; see `ChildProcess.stop`). Publishes
    /// `stopRequested` first. Returns once the process has exited; `processExited` follows on the subscriptions.
    public func stop(_ policy: StopPolicy = .standard) async -> ProcessExit {
        start()
        let publish = state.withLock { state -> Bool in
            // Set before the child is signalled, so an error result caused by the stop is not reported as an error.
            state.mapper.noteInterruptRequested()
            guard !state.stopPublished else { return false }
            state.stopPublished = true
            return true
        }
        if publish {
            events.yield(.stopRequested)
        }
        return await process.stop(policy)
    }

    /// Returns once `processExited` was published. Starts the session if it is not started yet, as `stop(_:)`
    /// does; otherwise the wait would never end.
    public func waitUntilFinished() async {
        start()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = state.withLock { state -> Bool in
                if state.finished { return true }
                state.finishWaiters.append(continuation)
                return false
            }
            if done {
                continuation.resume()
            }
        }
    }

    /// Stderr lines read so far, including lines that no subscriber received.
    var stderrLinesConsumed: Int {
        state.withLock { $0.stderrLinesConsumed }
    }

    // MARK: - Tasks

    /// Reads stdout and stderr to the end, then waits for the exit. Stdout and stderr are read while the process
    /// runs. After the exit, the queued writes are finished and the sender is awaited: a write that fails now (stdin
    /// is closed) still reports its resolution, because `finishResponse` runs before anything below. Only then are
    /// the remaining pending requests cancelled, `processExited` published, and the streams finished.
    private func runLifecycle(sender: Task<Void, Never>) async {
        async let stdout: Void = consumeStdout()
        async let stderr: Void = consumeStderr()
        _ = await (stdout, stderr)
        let exit = await awaitExit()
        jobs.finish()
        await sender.value
        let drained = state.withLock { $0.mapper.drainPending() }
        for request in drained {
            events.yield(.requestResolved(RequestResolution(
                requestId: request.id, outcome: .cancelled, decidedBy: .app, message: "process exited"
            )))
        }
        events.yield(.processExited(exit))
        events.finish()
        let pendingSwitches = state.withLock { state -> [CheckedContinuation<Result<String, ClaudeSessionError>, Never>] in
            let pending = Array(state.pendingModelSwitches.values)
            state.pendingModelSwitches = [:]
            return pending
        }
        for continuation in pendingSwitches {
            continuation.resume(returning: .failure(.stdinClosed))
        }
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.finished = true
            let waiters = state.finishWaiters
            state.finishWaiters = []
            return waiters
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func consumeStdout() async {
        for await line in process.stdoutLines {
            let mapped = state.withLock { $0.mapper.map(stdout: line) }
            for event in mapped {
                events.yield(event)
            }
            if let reply = Self.modelSwitchReply(line) {
                finishModelSwitch(reply.requestId, reply.result)
            }
        }
    }

    /// The reply to a `set_model` request, if `line` is one: the reported model on success, a failure otherwise.
    static func modelSwitchReply(_ line: ProcessLine) -> (requestId: String, result: Result<String, ClaudeSessionError>)? {
        guard let value = try? JSONValue(parsing: line.bytes), value["type"]?.stringValue == "control_response",
              let response = value["response"], let requestId = response["request_id"]?.stringValue,
              requestId.hasPrefix("amw-model-") else {
            return nil
        }
        if response["subtype"]?.stringValue == "success" {
            return (requestId, .success(response["response"]?["model"]?.stringValue ?? ""))
        }
        return (requestId, .failure(.modelSwitchFailed))
    }

    /// Resumes the waiting switch `requestId` once. A later call for the same id does nothing.
    private func finishModelSwitch(_ requestId: String, _ result: Result<String, ClaudeSessionError>) {
        let continuation = state.withLock { $0.pendingModelSwitches.removeValue(forKey: requestId) }
        continuation?.resume(returning: result)
    }

    /// Switches the model of the live process (`set_model`, S8). Returns the model id the CLI reports. Fails with
    /// `modelSwitchFailed` if the CLI refuses or does not answer within `timeout`.
    public func setModel(_ model: ClaudeModel, timeout: Duration = .seconds(10)) async throws(ClaudeSessionError) -> String {
        start()
        let requestId = state.withLock { state -> String in
            state.modelSwitchCount += 1
            return "amw-model-\(state.modelSwitchCount)"
        }
        let line: String
        do {
            line = try ClaudeInput.setModel(requestId: requestId, model: model.rawValue).line()
        } catch {
            throw .encodingFailed
        }
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<Result<String, ClaudeSessionError>, Never>) in
            state.withLock { $0.pendingModelSwitches[requestId] = continuation }
            Task {
                try? await Task.sleep(for: timeout)
                self.finishModelSwitch(requestId, .failure(.modelSwitchFailed))
            }
            Task {
                if case .failure(let error) = await self.write(line) {
                    self.finishModelSwitch(requestId, .failure(error))
                }
            }
        }
        switch outcome {
        case .success(let reported): return reported
        case .failure(let error): throw error
        }
    }

    private func consumeStderr() async {
        for await line in process.stderrLines {
            let event = state.withLock { state -> AgentEvent in
                state.stderrLinesConsumed += 1
                return state.mapper.map(stderr: line)
            }
            events.yield(event)
        }
    }

    /// Writes the queued lines one after another, and reports each result to its caller.
    private func runSender() async {
        for await job in jobStream {
            if let gate = job.gate, !gate.claim() {
                // Cancelled while queued: never written, and the in-flight mark is cleared by `finishResponse`.
                job.completion(.failure(.cancelled))
                continue
            }
            let result: Result<Void, ClaudeSessionError>
            // The watchdog reports a stalled write and stops the session. The write itself keeps its real outcome:
            // once the child is gone it fails, so no line can arrive after the stop (B4).
            let watchdog = Task { [self] in
                do {
                    try await Task.sleep(for: stdinWriteTimeout)
                } catch {
                    return
                }
                stdinStalled()
            }
            do {
                try await process.send(line: job.line)
                result = .success(())
            } catch {
                result = .failure(Self.claudeError(error))
            }
            watchdog.cancel()
            await afterWrite()
            job.completion(result)
        }
    }

    /// Reports a stalled stdin write once, and stops the session with the stall policy (B4). A session that is already
    /// stopping or finished gets no notice and no second stop: the user has already ended it.
    private func stdinStalled() {
        let first = state.withLock { state -> Bool in
            guard !state.stdinStalled, !state.stopPublished, !state.finished else { return false }
            state.stdinStalled = true
            return true
        }
        guard first else { return }
        events.yield(.hostNotice(AgentError(
            message: "Claude did not read its input in time. The session is stopped.",
            code: HostNoticeCode.stdinWriteTimedOut.rawValue)))
        Task { _ = await self.stop(self.stallStopPolicy) }
    }

    /// `waitForExit` throws only if the waiting task is cancelled; the lifecycle task is never cancelled.
    private func awaitExit() async -> ProcessExit {
        while true {
            if let exit = try? await process.waitForExit() {
                return exit
            }
        }
    }

    // MARK: - Helpers

    /// Queues a line and waits until it is written, or fails.
    private func write(_ line: String) async -> Result<Void, ClaudeSessionError> {
        await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, ClaudeSessionError>, Never>) in
            let job = Job(line: line) { result in
                continuation.resume(returning: result)
            }
            if !enqueue(job) {
                continuation.resume(returning: .failure(.stdinClosed))
            }
        }
    }

    /// Hands a job to the sender. `false` if the sender has stopped (the session has finished).
    private func enqueue(_ job: Job) -> Bool {
        if case .enqueued = jobs.yield(job) {
            return true
        }
        return false
    }

    /// Updates the state after a response was written or failed. A successful write removes the pending request
    /// and publishes its resolution, unless a tool result or the exit has already removed it.
    private func finishResponse(
        _ requestId: String,
        decision: ClaudeRequestDecision,
        decidedBy: ResolutionSource,
        ruleId: String?,
        ruleSummary: RuleSummary?,
        result: Result<Void, ClaudeSessionError>
    ) {
        let resolution = state.withLock { state -> RequestResolution? in
            state.inFlight.remove(requestId)
            guard case .success = result, state.mapper.removePending(requestId) != nil else { return nil }
            return Self.resolution(requestId: requestId, decision: decision, decidedBy: decidedBy,
                                   ruleId: ruleId, ruleSummary: ruleSummary)
        }
        if let resolution {
            events.yield(.requestResolved(resolution))
        }
    }

    /// The control_response line for a decision. Checks that the decision fits the kind of the request first.
    private static func responseLine(
        requestId: String,
        pending: ClaudePendingRequest,
        decision: ClaudeRequestDecision
    ) throws(ClaudeSessionError) -> String {
        switch (pending.kind, decision) {
        case (.permission, .answer):
            throw .decisionDoesNotFit(requestId)
        case (.question, .allow):
            throw .decisionDoesNotFit(requestId)
        case (_, .allow(let updatedInput?)) where updatedInput.objectValue == nil:
            throw .decisionDoesNotFit(requestId)
        default:
            break
        }
        do {
            return try ClaudeInput.controlResponse(requestId: requestId, decision: decision, originalInput: pending.input).line()
        } catch {
            throw .encodingFailed
        }
    }

    private static func resolution(
        requestId: String,
        decision: ClaudeRequestDecision,
        decidedBy: ResolutionSource,
        ruleId: String?,
        ruleSummary: RuleSummary?
    ) -> RequestResolution {
        switch decision {
        case .allow:
            return RequestResolution(requestId: requestId, outcome: .allowed, decidedBy: decidedBy,
                                     ruleId: ruleId, ruleSummary: ruleSummary)
        case .deny(let message):
            return RequestResolution(requestId: requestId, outcome: .denied, decidedBy: decidedBy, message: message,
                                     ruleId: ruleId, ruleSummary: ruleSummary)
        case .answer(let answers):
            return RequestResolution(requestId: requestId, outcome: .answered, decidedBy: decidedBy, answers: answers,
                                     ruleId: ruleId, ruleSummary: ruleSummary)
        }
    }

    private static func claudeError(_ error: any Error) -> ClaudeSessionError {
        switch error as? ProcessIOError {
        case .stdinClosed?:
            return .stdinClosed
        case .writeFailed(let errno)?:
            return .writeFailed(errno: errno)
        case .invalidLine?, nil:
            return .encodingFailed
        }
    }
}
