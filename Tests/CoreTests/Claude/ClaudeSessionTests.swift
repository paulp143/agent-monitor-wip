import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ClaudeSession", .reapsChildProcesses, .timeLimit(.minutes(1)))
struct ClaudeSessionTests {
    typealias Fake = ClaudeFakeChild

    /// Starts a session on the permission recording: stdout up to the control_request, stdin echoed to stderr.
    private func permissionSession(_ directory: String) throws -> (session: ClaudeSession, events: EventCollector, requestId: String) {
        let records = try ClaudeFixture.load("permission_allow")
        let end = try #require(records.firstIndex { $0.dir == "out" && $0.line["type"]?.stringValue == "control_request" })
        let out = try Fake.writeLines(try Fake.outTexts(records[...end]), named: "out.ndjson", in: directory)
        let requestId = try #require(records[end].line["request_id"]?.stringValue)
        let process = try Fake.launch("cat \"$1\"; exec cat >&2", files: [out])
        let session = ClaudeSession(process: process, resumedSessionId: nil)
        return (session, EventCollector(session.subscribe()), requestId)
    }

    /// The `control_request` input of the permission recording, needed to compare the echoed response.
    private func permissionInput() throws -> JSONValue {
        let request = try #require(try ClaudeFixture.outLines("permission_allow").first {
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
}
