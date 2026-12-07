import Foundation
import Synchronization
import Testing
@testable import AgentMonitorCore

@Suite("ClaudeSession", .reapsChildProcesses, .timeLimit(.minutes(1)))
struct ClaudeSessionTests {
    typealias Fake = ClaudeFakeChild

    /// Starts a session on the permission recording: stdout up to the control_request, stdin echoed to stderr.
    private func permissionSession(
        _ directory: String,
        afterWrite: @escaping @Sendable () async -> Void = {}
    ) throws -> (session: ClaudeSession, events: EventCollector, requestId: String) {
        let records = try ClaudeFixture.load("permission_allow")
        let end = try #require(records.firstIndex { $0.dir == "out" && $0.line["type"]?.stringValue == "control_request" })
        let out = try Fake.writeLines(try Fake.outTexts(records[...end]), named: "out.ndjson", in: directory)
        let requestId = try #require(records[end].line["request_id"]?.stringValue)
        let process = try Fake.launch("cat \"$1\"; exec cat >&2", files: [out])
        let session = ClaudeSession(process: process, resumedSessionId: nil, afterWrite: afterWrite)
        return (session, EventCollector(session.subscribe()), requestId)
    }

    /// The `control_request` input of the permission recording, needed to compare the echoed response.
    private func permissionInput() throws -> JSONValue {
        let request = try #require(try ClaudeFixture.outLines("permission_allow").first {
            $0["type"]?.stringValue == "control_request"
        })
        return try #require(request["request"]?["input"])
    }

    /// The `control_request` input of the ask_user recording, needed to compare the echoed answer.
    private func questionInput() throws -> JSONValue {
        let request = try #require(try ClaudeFixture.outLines("ask_user").first {
            $0["type"]?.stringValue == "control_request"
        })
        return try #require(request["request"]?["input"])
    }

    /// The error of a `respond` call, or `nil` if it succeeded.
    private func attemptRespond(_ session: ClaudeSession, _ requestId: String) async -> ClaudeSessionError? {
        do {
            try await session.respond(to: requestId, with: .allow(updatedInput: nil), decidedBy: .user, ruleId: nil)
            return nil
        } catch {
            return error
        }
    }

    // MARK: T12 - stream consumption, stderr, send

    @Test("fixture text lines arrive as events, start with processStarted and end with processExited")
    func fixtureLinesBecomeEvents() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let out = try Fake.writeLines(try Fake.outTexts(try ClaudeFixture.load("text")), named: "out.ndjson", in: directory)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\"", files: [out]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()
        await events.finished()
        #expect(events.snapshot.map(\.kind) == ["processStarted", "sessionInfo", "assistantText", "rateLimit", "turnEnded", "processExited"])
    }

    @Test("stderr is consumed with no subscriber")
    func stderrIsConsumedWithoutSubscriber() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let lines = (1...5).map { "stderr line \($0)" }
        let file = try Fake.writeLines(lines, named: "err.txt", in: directory)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\" >&2; exit 0", files: [file]), resumedSessionId: nil)
        session.start()
        await session.waitUntilFinished()
        #expect(session.stderrLinesConsumed == 5)
    }

    @Test("send(prompt:) publishes userMessage and writes the user line")
    func sendPublishesAndWrites() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let empty = try Fake.writeLines([], named: "out.ndjson", in: directory)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\"; exec cat >&2", files: [empty]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()
        let prompt = "Remember the word: kiwi. Reply with ok."
        try await session.send(prompt: prompt)
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        #expect(snapshot.contains(.userMessage(UserMessage(text: prompt, isSynthetic: false))))
        // The child echoed the line it read; it equals the recorded user line of resume_1.
        let recorded = try #require(try ClaudeFixture.load("resume_1").first { $0.dir == "in" }).line
        let echoed = try #require(try Fake.stderrObjects(snapshot, type: "user").first)
        #expect(echoed == recorded)
    }

    @Test("send with a control origin publishes it on the userMessage and writes the same line")
    func sendWithControlOriginPublishesAndWrites() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let empty = try Fake.writeLines([], named: "out.ndjson", in: directory)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\"; exec cat >&2", files: [empty]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()
        let prompt = "Remember the word: kiwi. Reply with ok."
        let origin = ControlOrigin(callerSession: SessionID())
        try await session.send(prompt: prompt, skill: nil, control: origin)
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        #expect(snapshot.contains(.userMessage(UserMessage(text: prompt, control: origin))))
        // The stdin line is the same as without a control origin: the origin is only a label in the log.
        let echoed = try #require(try Fake.stderrObjects(snapshot, type: "user").first)
        let recorded = try #require(try ClaudeFixture.load("resume_1").first { $0.dir == "in" }).line
        #expect(echoed == recorded)
    }

    @Test("a failed prompt write is a host notice with its host code, not a CLI agentError")
    func failedPromptWritePublishesHostNotice() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let marker = directory + "/prompt-failed"
        // Closes its end of stdin and says so, so the prompt write gets EPIPE. It stays alive until the test creates the
        // marker file, which happens only after send(prompt:) has thrown.
        let script = "exec 0<&-; echo ready; while [ ! -e \"$1\" ]; do sleep 0.01; done"
        let session = ClaudeSession(process: try Fake.launch(script, files: [marker]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "unknown" } }
        await #expect(throws: ClaudeSessionError.writeFailed(errno: EPIPE)) {
            try await session.send(prompt: "Reply with ok.")
        }
        try Data().write(to: URL(fileURLWithPath: marker))
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        let notice = AgentEvent.hostNotice(AgentError(message: "Writing the prompt to Claude failed.", code: "host.stdinWriteFailed"))
        #expect(snapshot.contains(notice))
        #expect(!snapshot.contains { $0.kind == "agentError" })
    }

    // MARK: T13 - permission responses

    @Test("waitUntilFinished before start starts the session and returns after processExited")
    func waitBeforeStartStartsAndReturns() async throws {
        let session = ClaudeSession(process: try Fake.launch("exit 0", files: []), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        let finished = Mutex(false)
        let waiting = Task {
            await session.waitUntilFinished()
            finished.withLock { $0 = true }
        }
        // Polls instead of awaiting, so a hang fails this test instead of blocking it.
        let deadline = ContinuousClock.now + .seconds(10)
        while !finished.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(finished.withLock { $0 })
        await waiting.value
        await events.finished()
        #expect(events.snapshot.map(\.kind) == ["processStarted", "processExited"])
    }

    @Test("send before start publishes processStarted before the userMessage")
    func sendBeforeStartPublishesProcessStartedFirst() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let empty = try Fake.writeLines([], named: "out.ndjson", in: directory)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\"; exec cat >&2", files: [empty]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        let prompt = "first prompt"
        let sending = Task { try await session.send(prompt: prompt) }
        try await events.waitUntil { $0.contains { $0.kind == "userMessage" } }
        let beforeStart = events.snapshot.map(\.kind)
        // A no-op once send has started the session; without it the send below would wait forever.
        session.start()
        #expect(beforeStart.first == "processStarted")
        try await sending.value
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
    }

    @Test("interrupt before start does not hang and writes the interrupt line")
    func interruptBeforeStartWrites() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let empty = try Fake.writeLines([], named: "out.ndjson", in: directory)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\"; exec cat >&2", files: [empty]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        try await ProcessTestSupport.withTimeout(.seconds(10)) {
            try await session.interrupt()
        }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        #expect(Fake.stderrTexts(events.snapshot).first == (try ClaudeInput.interrupt(requestId: "amw-int-1").line()))
    }

    @Test("respond allow writes the control_response and publishes requestResolved")
    func respondAllowWritesAndResolves() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, events, requestId) = try permissionSession(directory)
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        try await session.respond(to: requestId, with: .allow(updatedInput: nil), decidedBy: .user, ruleId: nil)
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        let echoes = try Fake.stderrObjects(snapshot, type: "control_response")
        #expect(echoes.count == 1)
        let expected = try ClaudeInput.controlResponse(
            requestId: requestId, decision: .allow(updatedInput: nil), originalInput: try permissionInput()
        ).line()
        let expectedValue = try JSONValue(parsing: Data(expected.utf8))
        #expect(echoes.first == expectedValue)
        #expect(snapshot.contains(.requestResolved(RequestResolution(requestId: requestId, outcome: .allowed, decidedBy: .user))))
    }

    @Test("respond to an unknown id throws requestNotPending")
    func respondToUnknownIdThrows() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, _, _) = try permissionSession(directory)
        session.start()
        await #expect(throws: ClaudeSessionError.requestNotPending("missing")) {
            try await session.respond(to: "missing", with: .deny(message: "no"), decidedBy: .user, ruleId: nil)
        }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
    }

    @Test("two concurrent responds for one id write exactly one control_response line")
    func concurrentRespondsWriteOnce() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, events, requestId) = try permissionSession(directory)
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        async let first = attemptRespond(session, requestId)
        async let second = attemptRespond(session, requestId)
        let results = await [first, second]
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        #expect(results.filter { $0 == nil }.count == 1)
        #expect(results.compactMap { $0 } == [.requestNotPending(requestId)])
        #expect(try Fake.stderrObjects(snapshot, type: "control_response").count == 1)
        #expect(snapshot.filter { $0.kind == "requestResolved" }.count == 1)
    }

    @Test("a pending request is cancelled before processExited when the child exits, and respond then throws")
    func pendingRequestIsCancelledOnExit() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let records = try ClaudeFixture.load("permission_allow")
        let end = try #require(records.firstIndex { $0.dir == "out" && $0.line["type"]?.stringValue == "control_request" })
        let out = try Fake.writeLines(try Fake.outTexts(records[...end]), named: "out.ndjson", in: directory)
        let requestId = try #require(records[end].line["request_id"]?.stringValue)
        // The child exits on its own, so the request is still pending at exit.
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\"; exit 0", files: [out]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()
        await events.finished()
        let snapshot = events.snapshot
        let resolution = RequestResolution(requestId: requestId, outcome: .cancelled, decidedBy: .app, message: "process exited")
        let resolved = try #require(snapshot.firstIndex(of: .requestResolved(resolution)))
        let exited = try #require(snapshot.firstIndex { $0.kind == "processExited" })
        #expect(resolved < exited)
        #expect(snapshot.filter { $0.kind == "requestResolved" }.count == 1)
        await #expect(throws: ClaudeSessionError.requestNotPending(requestId)) {
            try await session.respond(to: requestId, with: .allow(updatedInput: nil), decidedBy: .user, ruleId: nil)
        }
    }

    @Test("a response that the child exits after reading is resolved before processExited")
    func resolutionOfAResponseIsPublishedBeforeExit() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let records = try ClaudeFixture.load("permission_allow")
        let end = try #require(records.firstIndex { $0.dir == "out" && $0.line["type"]?.stringValue == "control_request" })
        let out = try Fake.writeLines(try Fake.outTexts(records[...end]), named: "out.ndjson", in: directory)
        let requestId = try #require(records[end].line["request_id"]?.stringValue)
        // Prints the request, reads the response line from stdin, then exits at once.
        let process = try Fake.launch("cat \"$1\"; read -r line; exit 0", files: [out])
        // The write is done, but the result is not reported until the child has exited. This is the window in which
        // the exit could overtake the resolution; the wait makes it happen on every run.
        let session = ClaudeSession(process: process, resumedSessionId: nil, afterWrite: {
            do {
                _ = try await process.waitForExit()
            } catch {
                Issue.record("waiting for the child exit failed: \(error)")
            }
        })
        let events = EventCollector(session.subscribe())
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        try await session.respond(to: requestId, with: .allow(updatedInput: nil), decidedBy: .user, ruleId: nil)
        await events.finished()
        let snapshot = events.snapshot
        let resolution = RequestResolution(requestId: requestId, outcome: .allowed, decidedBy: .user)
        let resolved = try #require(snapshot.firstIndex(of: .requestResolved(resolution)))
        let exited = try #require(snapshot.firstIndex { $0.kind == "processExited" })
        #expect(resolved < exited)
        #expect(snapshot.filter { $0.kind == "requestResolved" }.count == 1)
    }

    /// Starts a session on the ask_user recording: stdout up to the AskUserQuestion control_request.
    private func questionSession(_ directory: String) throws -> (session: ClaudeSession, events: EventCollector, requestId: String) {
        let records = try ClaudeFixture.load("ask_user")
        let end = try #require(records.firstIndex { $0.dir == "out" && $0.line["type"]?.stringValue == "control_request" })
        let out = try Fake.writeLines(try Fake.outTexts(records[...end]), named: "out.ndjson", in: directory)
        let requestId = try #require(records[end].line["request_id"]?.stringValue)
        let process = try Fake.launch("cat \"$1\"; exec cat >&2", files: [out])
        let session = ClaudeSession(process: process, resumedSessionId: nil)
        return (session, EventCollector(session.subscribe()), requestId)
    }

    @Test("allow on a question throws decisionDoesNotFit and keeps the question pending")
    func allowOnQuestionDoesNotFit() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, events, requestId) = try questionSession(directory)
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "question" } }
        await #expect(throws: ClaudeSessionError.decisionDoesNotFit(requestId)) {
            try await session.respond(to: requestId, with: .allow(updatedInput: nil), decidedBy: .user, ruleId: nil)
        }
        await #expect(throws: ClaudeSessionError.decisionDoesNotFit(requestId)) {
            try await session.respond(to: requestId, with: .allow(updatedInput: .object([:])), decidedBy: .user, ruleId: nil)
        }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        // Still pending at the exit, so the only resolution is the cancellation of the exit.
        let cancelled = RequestResolution(requestId: requestId, outcome: .cancelled, decidedBy: .app, message: "process exited")
        #expect(events.snapshot.filter { $0.kind == "requestResolved" }.count == 1)
        #expect(events.snapshot.contains(.requestResolved(cancelled)))
        #expect(try Fake.stderrObjects(events.snapshot, type: "control_response").isEmpty)
    }

    @Test("an answer on a permission request throws decisionDoesNotFit and writes nothing")
    func answerOnPermissionDoesNotFit() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, events, requestId) = try permissionSession(directory)
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        await #expect(throws: ClaudeSessionError.decisionDoesNotFit(requestId)) {
            try await session.respond(to: requestId, with: .answer(["question": "Blue"]), decidedBy: .user, ruleId: nil)
        }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        #expect(try Fake.stderrObjects(events.snapshot, type: "control_response").isEmpty)
    }

    @Test("an updated input that is not a JSON object throws decisionDoesNotFit")
    func nonObjectUpdatedInputDoesNotFit() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, events, requestId) = try permissionSession(directory)
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        await #expect(throws: ClaudeSessionError.decisionDoesNotFit(requestId)) {
            try await session.respond(to: requestId, with: .allow(updatedInput: .string("not an object")), decidedBy: .user, ruleId: nil)
        }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        #expect(try Fake.stderrObjects(events.snapshot, type: "control_response").isEmpty)
    }

    @Test("respond with an answer to a question echoes the answers and resolves as answered")
    func answerToQuestionIsEchoedAndResolved() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, events, requestId) = try questionSession(directory)
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "question" } }
        let answers = ["Do you prefer red or blue?": "Blue"]
        try await session.respond(to: requestId, with: .answer(answers), decidedBy: .user, ruleId: nil)
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        let echoes = try Fake.stderrObjects(snapshot, type: "control_response")
        #expect(echoes.count == 1)
        let expected = try ClaudeInput.controlResponse(
            requestId: requestId, decision: .answer(answers), originalInput: try questionInput()
        ).line()
        #expect(echoes.first == (try JSONValue(parsing: Data(expected.utf8))))
        let resolution = RequestResolution(requestId: requestId, outcome: .answered, decidedBy: .user, answers: answers)
        #expect(snapshot.filter { $0.kind == "requestResolved" } == [.requestResolved(resolution)])
    }

    @Test("respond with deny(message:) echoes the denial and resolves as denied with the message and rule id")
    func denyPermissionIsEchoedAndResolved() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, events, requestId) = try permissionSession(directory)
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        let decision = ClaudeRequestDecision.deny(message: "Not in this project")
        try await session.respond(to: requestId, with: decision, decidedBy: .autoRule, ruleId: "r1")
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        let echoes = try Fake.stderrObjects(snapshot, type: "control_response")
        #expect(echoes.count == 1)
        let expected = try ClaudeInput.controlResponse(
            requestId: requestId, decision: decision, originalInput: try permissionInput()
        ).line()
        #expect(echoes.first == (try JSONValue(parsing: Data(expected.utf8))))
        let resolution = RequestResolution(
            requestId: requestId, outcome: .denied, decidedBy: .autoRule, message: "Not in this project", ruleId: "r1"
        )
        #expect(snapshot.filter { $0.kind == "requestResolved" } == [.requestResolved(resolution)])
    }

    // MARK: D15 - auto-allow

    @Test("autoAllow sends the original input and publishes decidedBy autoRule with rule id and summary")
    func autoAllowSendsOriginalInput() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, events, requestId) = try permissionSession(directory)
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        let rule = AutoRule(id: "rule-1", toolName: "Bash", pattern: "git status",
                            scope: .agentKind(.claude), createdAt: Date(timeIntervalSince1970: 1))
        try await session.autoAllow(requestId, rule: rule)
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        let echoes = try Fake.stderrObjects(snapshot, type: "control_response")
        let expected = try ClaudeInput.controlResponse(
            requestId: requestId, decision: .allow(updatedInput: nil), originalInput: try permissionInput()
        ).line()
        #expect(echoes == [try JSONValue(parsing: Data(expected.utf8))])
        let resolution = RequestResolution(
            requestId: requestId, outcome: .allowed, decidedBy: .autoRule, ruleId: "rule-1", ruleSummary: rule.summary
        )
        #expect(snapshot.filter { $0.kind == "requestResolved" } == [.requestResolved(resolution)])
    }

    @Test("autoAllow on a question id throws decisionDoesNotFit and writes nothing")
    func autoAllowOnQuestionWritesNothing() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, events, requestId) = try questionSession(directory)
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "question" } }
        let rule = AutoRule(id: "rule-2", toolName: "AskUserQuestion", pattern: nil,
                            scope: .agentKind(.claude), createdAt: Date(timeIntervalSince1970: 1))
        await #expect(throws: ClaudeSessionError.decisionDoesNotFit(requestId)) {
            try await session.autoAllow(requestId, rule: rule)
        }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        #expect(try Fake.stderrObjects(events.snapshot, type: "control_response").isEmpty)
    }

    @Test("a cancelled auto-allow that is still queued is never written")
    func cancelledQueuedAutoAllowIsNeverWritten() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let hold = WriteHold()
        let (session, events, requestId) = try permissionSession(directory, afterWrite: { await hold.pause() })
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        let rule = AutoRule(id: "rule-3", toolName: "Bash", pattern: "git status",
                            scope: .agentKind(.claude), createdAt: Date(timeIntervalSince1970: 1))
        // The prompt's write is held after it reached the child, so the auto-allow queues behind it.
        let prompt = Task { try await session.send(prompt: "hold the write") }
        try await hold.waitForArrivals(1)
        let autoAllow = Task { try await session.autoAllow(requestId, rule: rule) }
        autoAllow.cancel()
        await hold.release()
        _ = try? await prompt.value
        if case .success = await autoAllow.result {
            Issue.record("autoAllow reported success although it was cancelled while queued")
        }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        #expect(try Fake.stderrObjects(snapshot, type: "control_response").isEmpty)
        // The stop resolves the still-pending request as cancelled; an allow would mean the write happened.
        #expect(!snapshot.contains { event in
            if case .requestResolved(let resolution) = event { return resolution.outcome == .allowed }
            return false
        })
    }

    @Test("an auto-allow whose write is already on its way completes once, and a later answer is not pending")
    func writtenAutoAllowCompletesOnce() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let hold = WriteHold()
        let (session, events, requestId) = try permissionSession(directory, afterWrite: { await hold.pause() })
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        let rule = AutoRule(id: "rule-4", toolName: "Bash", pattern: "git status",
                            scope: .agentKind(.claude), createdAt: Date(timeIntervalSince1970: 1))
        let autoAllow = Task { try await session.autoAllow(requestId, rule: rule) }
        // The write reached the child and is held after it: cancelling now cannot withdraw it.
        try await hold.waitForArrivals(1)
        autoAllow.cancel()
        await hold.release()
        try await autoAllow.value
        await #expect(throws: ClaudeSessionError.requestNotPending(requestId)) {
            try await session.respond(to: requestId, with: .deny(message: "no"), decidedBy: .user, ruleId: nil)
        }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        #expect(try Fake.stderrObjects(snapshot, type: "control_response").count == 1)
        #expect(snapshot.filter { $0.kind == "requestResolved" }.count == 1)
        #expect(snapshot.contains { event in
            if case .requestResolved(let resolution) = event { return resolution.decidedBy == .autoRule }
            return false
        })
    }

    // MARK: T14 - interrupt, stop, order

    @Test("interrupt writes the interrupt line and the next error result maps to interrupted")
    func interruptGivesInterrupted() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let records = try ClaudeFixture.load("cancel")
        let index = try #require(records.firstIndex { $0.dir == "in" && $0.line["request"]?["subtype"]?.stringValue == "interrupt" })
        let before = try Fake.writeLines(try Fake.outTexts(records[..<index]), named: "before.ndjson", in: directory)
        let after = try Fake.writeLines(try Fake.outTexts(records[(index + 1)...]), named: "after.ndjson", in: directory)
        // Reads the interrupt line from stdin, echoes it to stderr, then emits the rest of the turn with its result.
        let script = "cat \"$1\"; read -r line; printf '%s\\n' \"$line\" >&2; cat \"$2\"; exec cat >&2"
        let session = ClaudeSession(process: try Fake.launch(script, files: [before, after]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()
        try await session.interrupt()
        try await events.waitUntil { $0.contains { $0.kind == "turnEnded" } }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        let end = try #require(ClaudeEventMapperTests.turnEnds(snapshot).first)
        #expect(end.outcome == .interrupted)
        let expectedLine = try ClaudeInput.interrupt(requestId: "amw-int-1").line()
        #expect(Fake.stderrTexts(snapshot).first == expectedLine)
    }

    @Test("an interrupt whose write fails does not make the next error result interrupted")
    func failedInterruptWriteLeavesFailedOutcome() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let errorResult = #"{"type":"result","subtype":"error_during_execution","is_error":true,"session_id":"s"}"#
        let result = try Fake.writeLines([errorResult], named: "result.ndjson", in: directory)
        let marker = directory + "/interrupt-failed"
        // Closes its end of stdin and says so, so the interrupt write gets EPIPE. It then waits for the marker file,
        // which the test creates only after interrupt() has thrown, and prints the error result after that.
        let script = "exec 0<&-; echo ready; while [ ! -e \"$2\" ]; do sleep 0.01; done; cat \"$1\""
        let session = ClaudeSession(process: try Fake.launch(script, files: [result, marker]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "unknown" } }
        await #expect(throws: ClaudeSessionError.writeFailed(errno: EPIPE)) {
            try await session.interrupt()
        }
        try Data().write(to: URL(fileURLWithPath: marker))
        try await events.waitUntil { $0.contains { $0.kind == "turnEnded" } }
        await session.waitUntilFinished()
        await events.finished()
        let end = try #require(ClaudeEventMapperTests.turnEnds(events.snapshot).first)
        #expect(end.outcome == .failed)
    }

    @Test("stop with a pending permission request cancels it, then publishes processExited with stopRequested")
    func stopCancelsPendingPermission() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let (session, events, requestId) = try permissionSession(directory)
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        let cancelled = RequestResolution(requestId: requestId, outcome: .cancelled, decidedBy: .app, message: "process exited")
        let resolved = try #require(snapshot.firstIndex(of: .requestResolved(cancelled)))
        let exited = try #require(snapshot.firstIndex { $0.kind == "processExited" })
        #expect(resolved < exited)
        #expect(snapshot.filter { $0.kind == "requestResolved" }.count == 1)
        guard case .processExited(let exit) = snapshot.last else {
            Issue.record("the last event is not processExited")
            return
        }
        #expect(exit.stopRequested)
    }

    @Test("a failed respond write keeps the request pending: a retry writes again and does not resolve it")
    func failedWriteKeepsRequestPending() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let records = try ClaudeFixture.load("permission_allow")
        let end = try #require(records.firstIndex { $0.dir == "out" && $0.line["type"]?.stringValue == "control_request" })
        let out = try Fake.writeLines(try Fake.outTexts(records[...end]), named: "out.ndjson", in: directory)
        let requestId = try #require(records[end].line["request_id"]?.stringValue)
        let marker = directory + "/responses-done"
        // Closes its end of stdin before it prints the request, so every write to stdin fails with EPIPE. It stays
        // alive until the test creates the marker file, which happens only after both responses have been attempted.
        // Once the child has exited, a write reports requestNotPending or stdinClosed instead, so the child must not
        // exit on a timer.
        let script = "exec 0<&-; cat \"$1\"; while [ ! -e \"$2\" ]; do sleep 0.01; done"
        let session = ClaudeSession(process: try Fake.launch(script, files: [out, marker]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }
        let first = await attemptRespond(session, requestId)
        let second = await attemptRespond(session, requestId)
        let errors = [first, second].compactMap { $0 }
        #expect(errors == [.writeFailed(errno: EPIPE), .writeFailed(errno: EPIPE)])
        try Data().write(to: URL(fileURLWithPath: marker))
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        // The failed writes resolved nothing; the request was still pending at the exit.
        let cancelled = RequestResolution(requestId: requestId, outcome: .cancelled, decidedBy: .app, message: "process exited")
        #expect(events.snapshot.filter { $0.kind == "requestResolved" } == [.requestResolved(cancelled)])
    }

    @Test("stop publishes stopRequested then processExited(stopRequested: true)")
    func stopPublishesStopRequested() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let empty = try Fake.writeLines([], named: "empty.ndjson", in: directory)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\"; exec cat >&2", files: [empty]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let snapshot = events.snapshot
        #expect(snapshot.map(\.kind) == ["processStarted", "stopRequested", "processExited"])
        guard case .processExited(let exit) = snapshot.last else {
            Issue.record("the last event is not processExited")
            return
        }
        #expect(exit.stopRequested)
    }

    @Test("100 sends enqueued one after another arrive in order")
    func sendsArriveInOrder() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let empty = try Fake.writeLines([], named: "empty.ndjson", in: directory)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\"; exec cat >&2", files: [empty]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()
        for index in 0..<100 {
            try await session.send(prompt: "message \(index)")
        }
        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
        let texts = try Fake.stderrObjects(events.snapshot, type: "user").map { echoed -> String in
            try #require(echoed["message"]?["content"]?[0]?["text"]?.stringValue)
        }
        #expect(texts == (0..<100).map { "message \($0)" })
    }

    @Test("setModel returns the model the CLI reports")
    func setModelReturnsReportedModel() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let reply = #"{"type":"control_response","response":{"subtype":"success","request_id":"amw-model-1","response":{"model":"claude-sonnet-5-5"}}}"#
        let file = try Fake.writeLines([reply], named: "out.ndjson", in: directory)
        // Answers only after the request line has arrived, so the reply cannot come before the request is registered.
        let session = ClaudeSession(process: try Fake.launch("read line; cat \"$1\"; cat >/dev/null", files: [file]), resumedSessionId: nil)
        session.start()
        let model = try await session.setModel(.sonnet)
        #expect(model == "claude-sonnet-5-5")
        _ = await session.stop()
    }

    @Test("setModel without a reply fails after the timeout")
    func setModelWithoutReplyTimesOut() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let empty = try Fake.writeLines([], named: "out.ndjson", in: directory)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\" >/dev/null; cat >/dev/null", files: [empty]), resumedSessionId: nil)
        session.start()
        await #expect(throws: ClaudeSessionError.modelSwitchFailed) {
            _ = try await session.setModel(.haiku, timeout: .milliseconds(200))
        }
        _ = await session.stop()
    }

    // MARK: - stdin write limit (B4)

    @Test("a prompt write that the child never reads times out and stops the session")
    func aPromptWriteThatTheChildNeverReadsTimesOutAndStopsTheSession() async throws {
        let process = try Fake.launch("exec sleep 60", files: [])
        let session = ClaudeSession(process: process, resumedSessionId: nil, afterWrite: {},
                                    stdinWriteTimeout: .milliseconds(200), stallStopPolicy: ProcessTestSupport.fastStop)
        let events = EventCollector(session.subscribe())
        let clock = ContinuousClock()
        let start = clock.now

        await #expect(throws: ClaudeSessionError.self) {
            try await session.send(prompt: String(repeating: "a", count: 1 << 20))
        }
        try await events.waitUntil { collected in
            collected.contains { if case .processExited = $0 { return true } else { return false } }
        }

        #expect(clock.now - start < .seconds(5))
        let notices = events.snapshot.filter { event in
            if case .hostNotice(let error) = event { return error.code == HostNoticeCode.stdinWriteTimedOut.rawValue }
            return false
        }
        #expect(notices.count == 1)
        if case .processExited(let exit) = events.snapshot.last {
            #expect(exit.stopRequested)
        } else {
            Issue.record("the last event is not processExited")
        }
    }

    @Test("a write within the limit raises no timeout notice")
    func aWriteWithinTheLimitRaisesNoTimeoutNotice() async throws {
        let process = try Fake.launch("exec cat >/dev/null", files: [])
        let session = ClaudeSession(process: process, resumedSessionId: nil, afterWrite: {},
                                    stdinWriteTimeout: .seconds(5), stallStopPolicy: ProcessTestSupport.fastStop)
        let events = EventCollector(session.subscribe())

        try await session.send(prompt: String(repeating: "a", count: 1 << 20))
        _ = await session.stop(ProcessTestSupport.fastStop)

        let notices = events.snapshot.filter { event in
            if case .hostNotice(let error) = event { return error.code == HostNoticeCode.stdinWriteTimedOut.rawValue }
            return false
        }
        #expect(notices.isEmpty)
    }

    // MARK: - Repeated request id (B5)

    @Test("a repeated request id is reported and the first request can still be answered")
    func aRepeatedRequestIdIsReportedAndTheFirstRequestCanStillBeAnswered() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let records = try ClaudeFixture.load("permission_allow")
        let end = try #require(records.firstIndex { $0.dir == "out" && $0.line["type"]?.stringValue == "control_request" })
        var lines = try Fake.outTexts(records[...end])
        if let request = lines.last { lines.append(request) }
        let out = try Fake.writeLines(lines, named: "out.ndjson", in: directory)
        let requestId = try #require(records[end].line["request_id"]?.stringValue)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\"; exec cat >&2", files: [out]), resumedSessionId: nil)
        let events = EventCollector(session.subscribe())
        session.start()

        try await events.waitUntil { $0.contains { $0.kind == "hostNotice" } }
        #expect(events.snapshot.filter { $0.kind == "permissionRequest" }.count == 1)
        #expect(await attemptRespond(session, requestId) == nil)

        _ = await session.stop(ProcessTestSupport.stopPolicy(expecting: .closeStdin))
        await session.waitUntilFinished()
        await events.finished()
    }

}

/// Pauses the sender after each stdin write, until `release()`. Lets a test cancel an auto-allow while its write is
/// queued behind a held write, or already written.
private actor WriteHold {
    private var held = true
    private var arrivals = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Called by the sender after each write: counts it, and waits while the hold is on.
    func pause() async {
        arrivals += 1
        guard held else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitForArrivals(_ count: Int) async throws {
        while arrivals < count {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func release() {
        held = false
        let pending = waiters
        waiters = []
        for waiter in pending {
            waiter.resume()
        }
    }

}
