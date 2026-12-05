import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("SessionMetadata")
struct SessionMetadataTests {
    // 2026-12-04T10:15:30.250Z
    private let stamp = Date(timeIntervalSince1970: 1_796_379_330.25)
    private let sessionUUID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    private func makeProject() -> Project {
        Project(directory: URL(filePath: "/x/proj", directoryHint: .isDirectory))
    }

    private func makeMetadata(name: String? = nil) -> SessionMetadata {
        SessionMetadata(
            id: SessionID(uuid: sessionUUID), name: name, project: makeProject(),
            agentKind: .claude, createdAt: stamp
        )
    }

    @Test("session ids are written as lowercase UUID strings")
    func sessionIdFormat() throws {
        let data = try PersistenceCoding.makeEncoder().encode(SessionID(uuid: sessionUUID))
        #expect(String(data: data, encoding: .utf8) == "\"00000000-0000-4000-8000-000000000001\"")
        #expect(SessionID(uuid: sessionUUID).description == "00000000-0000-4000-8000-000000000001")
    }

    @Test("golden JSON with the nine stable keys, and no cliSessionId while it is nil")
    func goldenJSON() throws {
        let data = try PersistenceCoding.makeEncoder().encode(makeMetadata())
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text == "{\"agentKind\":\"claude\",\"createdAt\":\"2026-12-04T10:15:30.250Z\",\"formatVersion\":1,"
            + "\"id\":\"00000000-0000-4000-8000-000000000001\",\"name\":\"proj\",\"project\":\"/x/proj\","
            + "\"status\":{\"state\":\"starting\"},\"updatedAt\":\"2026-12-04T10:15:30.250Z\"}")
    }

    @Test("the default name is the project's display name")
    func defaultName() {
        #expect(makeMetadata().name == "proj")
        #expect(makeMetadata(name: "Renamed").name == "Renamed")
    }

    @Test("updatedAt defaults to createdAt")
    func updatedAtDefault() {
        #expect(makeMetadata().updatedAt == stamp)
    }

    @Test("update copies the status and the CLI session id, and sets updatedAt")
    func updateFromState() {
        var metadata = makeMetadata()
        let later = stamp.addingTimeInterval(60)
        let state = SessionState.reduce([.processStarted(ProcessStart()), .sessionInfo(SessionInfo(sessionId: "c1")), .userMessage(UserMessage(text: "hi"))])
        metadata.update(from: state, at: later)
        #expect(metadata.status == .running)
        #expect(metadata.cliSessionId == "c1")
        #expect(metadata.updatedAt == later)
    }

    @Test("update keeps an earlier CLI session id when the state has none")
    func updateKeepsCliSessionId() {
        var metadata = makeMetadata()
        metadata.cliSessionId = "c0"
        metadata.update(from: SessionState(), at: stamp)
        #expect(metadata.cliSessionId == "c0")
        #expect(metadata.status == .starting)
    }

    @Test("a stored record round trips through PersistenceCoding")
    func roundTrip() throws {
        var metadata = makeMetadata(name: "Work")
        metadata.cliSessionId = "c1"
        metadata.status = .needsYou(.permission)
        metadata.updatedAt = stamp.addingTimeInterval(5)
        let data = try PersistenceCoding.makeEncoder().encode(metadata)
        #expect(try PersistenceCoding.makeDecoder().decode(SessionMetadata.self, from: data) == metadata)
    }

    @Test("a relative project path in the record throws")
    func relativeProjectThrows() {
        let text = "{\"agentKind\":\"claude\",\"createdAt\":\"2026-12-04T10:15:30.250Z\",\"formatVersion\":1,"
            + "\"id\":\"00000000-0000-4000-8000-000000000001\",\"name\":\"x\",\"project\":\"relative/x\","
            + "\"status\":{\"state\":\"stopped\"},\"updatedAt\":\"2026-12-04T10:15:30.250Z\"}"
        #expect(throws: (any Error).self) {
            try PersistenceCoding.makeDecoder().decode(SessionMetadata.self, from: Data(text.utf8))
        }
    }

    @Test("update ignoring a pending id does not persist needsYou")
    func updateIgnoringPendingId() {
        let started: [AgentEvent] = [.processStarted(ProcessStart()), .userMessage(UserMessage(text: "go")),
                                     .permissionRequest(PermissionRequest(id: "p1", toolName: "Bash", input: ["command": "ls"]))]
        let state = SessionState.reduce(started)
        var metadata = makeMetadata()
        metadata.update(from: state, at: stamp, ignoring: ["p1"])
        #expect(metadata.status == .running)
        metadata.update(from: state, at: stamp)
        #expect(metadata.status == .needsYou(.permission))
    }
}
