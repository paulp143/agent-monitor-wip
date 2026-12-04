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

    /// Waits until a snapshot of `id` with `status` was published.
    private func waitForStatus(_ fixture: Fixture, _ id: SessionID, _ status: SessionStatus) async throws {
        try await fixture.updates.waitUntil { updates in
            updates.contains { update in
                if case .snapshot(let snapshot) = update { return snapshot.id == id && snapshot.status == status }
                return false
            }
        }
    }

    @Test("send right after create is accepted")
    func sendAfterCreate() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)

        try await fixture.store.send("hi", to: id)

        #expect(try #require(fixture.launcher.handles.first).prompts == ["hi"])
    }

    @Test("respond forwards allow")
    func respondForwardsAllow() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.permissionRequest(PermissionRequest(id: "p1", toolName: "Bash", toolCallId: "t1", input: .object([:]))))
        try await waitForStatus(fixture, id, .needsYou(.permission))

        try await fixture.store.respond(to: "p1", in: id, with: .allow)

        #expect(fake.responses == [FakeAgentSession.Response(requestId: "p1", decision: .allow)])
    }

    @Test("respond to a request no longer pending gives a non-fatal agent error")
    func respondNotPendingIsNonFatal() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.permissionRequest(PermissionRequest(id: "p1", toolName: "Bash", toolCallId: "t1", input: .object([:]))))
        try await waitForStatus(fixture, id, .needsYou(.permission))
        fake.configure(respondError: ClaudeSessionError.requestNotPending("p1"))

        var thrown: SessionStoreError?
        do {
            try await fixture.store.respond(to: "p1", in: id, with: .allow)
        } catch {
            thrown = error
        }
        guard case .agent = thrown else {
            Issue.record("expected an agent error, got \(String(describing: thrown))")
            return
        }
        #expect(try MetadataFile.read(id, in: fixture.directory).status == .needsYou(.permission))
    }

    @Test("send while running throws busy")
    func sendWhileRunningIsBusy() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.assistantText(AssistantText(text: "working")))
        try await waitForStatus(fixture, id, .running)

        await #expect(throws: SessionStoreError.busy(id)) {
            try await fixture.store.send("again", to: id)
        }
    }

    @Test("send with a pending request throws busy")
    func sendWithPendingIsBusy() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.permissionRequest(PermissionRequest(id: "p1", toolName: "Bash", toolCallId: "t1", input: .object([:]))))
        try await waitForStatus(fixture, id, .needsYou(.permission))

        await #expect(throws: SessionStoreError.busy(id)) {
            try await fixture.store.send("again", to: id)
        }
    }

    @Test("send to a stopped session resumes first, with --resume of the CLI id")
    func sendToStoppedResumes() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let first = try #require(fixture.launcher.handles.first)
        first.emit(.sessionInfo(SessionInfo(sessionId: "cli-1")))
        first.emit(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: nil)))
        try await waitForStatus(fixture, id, .stopped)

        try await fixture.store.send("again", to: id)

        #expect(fixture.launcher.requests.last == LaunchRequest(project: fixture.project, resumeCliSessionId: "cli-1"))
        #expect(fixture.launcher.handles.count == 2)
        #expect(try #require(fixture.launcher.handles.last).prompts == ["again"])
    }

    @Test("send after a launch failure relaunches with the same pendingCliSessionId")
    func sendAfterLaunchFailureRelaunches() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.failNextLaunch()
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let pending = try #require(try MetadataFile.read(id, in: fixture.directory).pendingCliSessionId)

        try await fixture.store.send("retry", to: id)

        #expect(fixture.launcher.requests.last == LaunchRequest(project: fixture.project, newCliSessionId: pending))
        #expect(try #require(fixture.launcher.handles.first).prompts == ["retry"])
    }

    @Test("a never-prompted session relaunches with --session-id and the same UUID")
    func neverPromptedRelaunchesWithSessionId() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let pending = try #require(try MetadataFile.read(id, in: fixture.directory).pendingCliSessionId)
        let first = try #require(fixture.launcher.handles.first)
        first.emit(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: nil)))
        try await waitForStatus(fixture, id, .stopped)

        try await fixture.store.send("first words", to: id)

        #expect(fixture.launcher.requests.last == LaunchRequest(project: fixture.project, newCliSessionId: pending))
    }

    @Test("a rejected resume id gives needsYou(crashed) with stderr logged and no retry")
    func rejectedResumeIsCrashed() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let first = try #require(fixture.launcher.handles.first)
        first.emit(.sessionInfo(SessionInfo(sessionId: "cli-1")))
        first.emit(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: nil)))
        try await waitForStatus(fixture, id, .stopped)
        try await fixture.store.send("again", to: id)
        let second = try #require(fixture.launcher.handles.last)

        second.emit(.stderr(StderrLine(text: "No conversation found with session ID cli-1")))
        second.emit(.processExited(ProcessExit(termination: .exited(code: 1), stopRequested: false, stopStage: nil)))
        try await waitForStatus(fixture, id, .needsYou(.crashed))

        #expect(fixture.launcher.requests.count == 2)
        let contents = try SessionLogReader.read(url: fixture.directory.logURL(for: id))
        #expect(contents.records.contains { $0.event.kind == "stderr" })
    }

    @Test("acknowledge persists the status")
    func acknowledgePersists() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.sessionInfo(SessionInfo()))
        fake.emit(.turnEnded(TurnEnd(outcome: .completed)))
        try await waitForStatus(fixture, id, .needsYou(.turnEnded))

        await fixture.store.acknowledge(id)

        #expect(try MetadataFile.read(id, in: fixture.directory).status == .idle)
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
