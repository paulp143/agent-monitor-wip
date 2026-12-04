import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("SessionStore", .timeLimit(.minutes(1)))
struct SessionStoreTests {
    private struct Fixture {
        let root: URL
        let directory: SessionDirectory
        let launcher: FakeLauncher
        let store: SessionStore
        let updates: StreamCollector<SessionUpdate>
        let project: Project
    }

    /// A store on a new scratch folder. The folder is removed by the caller with `StorageTestSupport.remove`.
    private func makeFixture(environment: [String: String] = [:]) throws -> Fixture {
        let root = try StorageTestSupport.makeScratchFolder()
        let directory = try SessionDirectory.open(root: root)
        let launcher = FakeLauncher()
        // A fixed whole-second clock: the log stores milliseconds, so equality after a reload needs exact values.
        let store = SessionStore(
            directory: directory,
            launcher: launcher,
            redactor: CredentialRedactor(environment: environment),
            now: { Date(timeIntervalSince1970: 1_796_379_330) }
        )
        return Fixture(
            root: root, directory: directory, launcher: launcher, store: store,
            updates: StreamCollector(store.updates()), project: Project(directory: root)
        )
    }

    /// The updates of one session, in order.
    private func records(_ updates: [SessionUpdate], of id: SessionID) -> [(sequence: Int, record: AgentEventRecord)] {
        updates.compactMap { update in
            if case .record(let recordId, let sequence, let record) = update, recordId == id {
                return (sequence, record)
            }
            return nil
        }
    }

    @Test("create writes metadata and launches with a fresh newCliSessionId")
    func createWritesAndLaunches() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }

        let id = try await fixture.store.create(project: fixture.project, name: nil)

        let metadata = try MetadataFile.read(id, in: fixture.directory)
        let pending = try #require(metadata.pendingCliSessionId)
        #expect(UUID(uuidString: pending) != nil)
        #expect(metadata.cliSessionId == nil)
        #expect(metadata.status == .starting)
        #expect(fixture.launcher.requests == [LaunchRequest(project: fixture.project, newCliSessionId: pending)])
    }

    @Test("each event is logged before its snapshot is published")
    func logBeforeSnapshot() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        fake.emit(.assistantText(AssistantText(text: "hello")))
        try await fixture.updates.waitUntil { $0.contains { if case .record = $0 { true } else { false } } }

        let updates = fixture.updates.snapshot
        let index = try #require(updates.firstIndex { if case .record = $0 { true } else { false } })
        #expect(index + 1 < updates.count)
        guard case .snapshot = updates[index + 1] else {
            Issue.record("a snapshot must follow each record")
            return
        }
        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: id)).records
        for (_, record) in records(updates, of: id) {
            #expect(logged.contains(record))
        }
    }

    @Test("stderr is stored redacted")
    func stderrRedacted() async throws {
        let fixture = try makeFixture(environment: ["HTTPS_PROXY": "http://bob:pass-word@proxy.example:3128"])
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        fake.emit(.stderr(StderrLine(text: "login http://bob:pass-word@proxy.example failed")))
        try await fixture.updates.waitUntil { !self.records($0, of: id).isEmpty }

        let contents = try SessionLogReader.read(url: fixture.directory.logURL(for: id))
        #expect(contents.records.map(\.event) == [.stderr(StderrLine(text: "login http://<redacted>@proxy.example failed"))])
    }

    @Test("a launch failure gives needsYou(error)")
    func launchFailureIsNeedsYou() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.failNextLaunch()

        let id = try await fixture.store.create(project: fixture.project, name: nil)

        #expect(try MetadataFile.read(id, in: fixture.directory).status == .needsYou(.error))
        let contents = try SessionLogReader.read(url: fixture.directory.logURL(for: id))
        #expect(contents.records.contains { $0.event.kind == "launchFailed" })
    }

    @Test("create throws storage when the session cannot be written, and launches nothing")
    func createThrowsStorage() async throws {
        let fixture = try makeFixture()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.directory.sessionsURL.path(percentEncoded: false))
            StorageTestSupport.remove(fixture.root)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.directory.sessionsURL.path(percentEncoded: false))

        await #expect(throws: SessionStoreError.self) {
            _ = try await fixture.store.create(project: fixture.project, name: nil)
        }
        #expect(fixture.launcher.requests.isEmpty)
    }

    @Test("subscribe happens before start")
    func subscribeBeforeStart() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        _ = try await fixture.store.create(project: fixture.project, name: nil)

        let fake = try #require(fixture.launcher.handles.first)
        #expect(fake.subscribersAtStart == 1)
    }

    @Test("sessionInfo moves pendingCliSessionId to cliSessionId")
    func sessionInfoMovesId() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        fake.emit(.sessionInfo(SessionInfo(sessionId: "cli-9")))
        try await fixture.updates.waitUntil { updates in
            updates.contains { update in
                if case .snapshot(let snapshot) = update { return snapshot.metadata.cliSessionId == "cli-9" }
                return false
            }
        }

        let metadata = try MetadataFile.read(id, in: fixture.directory)
        #expect(metadata.cliSessionId == "cli-9")
        #expect(metadata.pendingCliSessionId == nil)
    }

    @Test("record sequences increase per session and transcript returns the current sequence")
    func sequencesIncrease() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        fake.emit(.userMessage(UserMessage(text: "one")))
        fake.emit(.assistantText(AssistantText(text: "two")))
        fake.emit(.turnEnded(TurnEnd(outcome: .completed)))
        try await fixture.updates.waitUntil { self.records($0, of: id).count == 3 }

        #expect(records(fixture.updates.snapshot, of: id).map(\.sequence) == [1, 2, 3])
        let transcript = try await fixture.store.transcript(id)
        #expect(transcript.sequence == 3)
        #expect(transcript.contents.records.count == 3)
    }

    @Test("rename persists the name")
    func renamePersists() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: "Old")

        try await fixture.store.rename(id, to: "Renamed")

        #expect(try MetadataFile.read(id, in: fixture.directory).name == "Renamed")
    }
}
