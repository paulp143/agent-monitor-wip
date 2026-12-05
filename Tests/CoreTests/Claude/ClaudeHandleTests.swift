import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ClaudeHandle", .reapsChildProcesses, .timeLimit(.minutes(1)))
struct ClaudeHandleTests {
    typealias Fake = ClaudeFakeChild

    @Test("allow maps to allow(updatedInput: nil) decided by user")
    func allowKeepsOriginalInput() async throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let records = try ClaudeFixture.load("permission_allow")
        let end = try #require(records.firstIndex { $0.dir == "out" && $0.line["type"]?.stringValue == "control_request" })
        let out = try Fake.writeLines(try Fake.outTexts(records[...end]), named: "out.ndjson", in: directory)
        let requestId = try #require(records[end].line["request_id"]?.stringValue)
        let session = ClaudeSession(process: try Fake.launch("cat \"$1\"; exec cat >&2", files: [out]), resumedSessionId: nil)
        let handle: any AgentSessionHandle = session
        let events = EventCollector(handle.subscribe())
        handle.start()
        try await events.waitUntil { $0.contains { $0.kind == "permissionRequest" } }

        try await handle.respond(to: requestId, with: .allow)
        await handle.stopSession()
        await session.waitUntilFinished()
        await events.finished()

        let snapshot = events.snapshot
        let echoes = try Fake.stderrObjects(snapshot, type: "control_response")
        #expect(echoes.count == 1)
        let originalInput = try #require(try ClaudeFixture.outLines("permission_allow").first {
            $0["type"]?.stringValue == "control_request"
        }?["request"]?["input"])
        let response = echoes.first?["response"]?["response"]
        #expect(response?["behavior"]?.stringValue == "allow")
        #expect(response?["updatedInput"] == originalInput)
        #expect(snapshot.contains(.requestResolved(RequestResolution(
            requestId: requestId, outcome: .allowed, decidedBy: .user
        ))))
    }
}
