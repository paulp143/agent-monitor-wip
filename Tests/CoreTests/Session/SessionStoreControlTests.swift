import Foundation
import Testing
@testable import AgentMonitorCore

/// Control-channel behavior of the store (D17): origin labels, the resume notice and the rules in CLI turns.
@Suite("SessionStore control", .timeLimit(.minutes(1)))
struct SessionStoreControlTests {
    private struct Fixture {
        let root: URL
        let directory: SessionDirectory
        let launcher: FakeLauncher
        let store: SessionStore
        let updates: StreamCollector<SessionUpdate>
        let project: Project
    }

    /// A store with a confirmed blocklist and the given rules, on a new scratch folder. The caller removes the folder.
    private func makeFixture(rules: (Project) -> [AutoRule] = { _ in [] }) throws -> Fixture {
        let root = try StorageTestSupport.makeScratchFolder()
        let project = Project(directory: root)
        try RuleFile.saveRules(rules(project), in: root)
        try RuleFile.confirmBlocklist(in: root, at: Date(timeIntervalSince1970: 1_796_379_330))
        let directory = try SessionDirectory.open(root: root)
        let launcher = FakeLauncher()
        let store = SessionStore(
            directory: directory,
            launcher: launcher,
            redactor: CredentialRedactor(environment: [:]),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            openLog: { url throws(StorageError) in try SessionLogWriter(url: url) },
            logLimit: SessionLogWriter.defaultLimit,
            deleteWaitTimeout: .seconds(10),
            rules: RuleBook(root: root),
            autoAllowTimeout: .seconds(5)
        )
        return Fixture(
            root: root, directory: directory, launcher: launcher, store: store,
            updates: StreamCollector(store.updates()), project: project
        )
    }

    private let origin = ControlOrigin(callerSession: SessionID())

    /// The records of one session published so far, in order.
    private func records(_ updates: [SessionUpdate], of id: SessionID) -> [AgentEventRecord] {
        updates.compactMap { update in
            if case .record(let recordId, _, let record) = update, recordId == id { return record }
            return nil
        }
    }

    private func isControlMessage(_ event: AgentEvent) -> Bool {
        if case .userMessage(let message) = event { return message.control != nil }
        return false
    }

    private func isResumeNotice(_ event: AgentEvent) -> Bool {
        if case .hostNotice(let error) = event {
            return error.code == HostNoticeCode.resumedFromControl.rawValue
        }
        return false
    }

    private func isProcessExit(_ event: AgentEvent) -> Bool {
        if case .processExited = event { return true }
        return false
    }

    /// Ends the live process of the first handle without a stop request, as if the CLI quit by itself.
    private func exitFirstProcess(_ fixture: Fixture) throws {
        let first = try #require(fixture.launcher.handles.first)
        first.emit(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: false, stopStage: nil)))
    }

    @Test("a control send logs the control origin")
    func controlSendLogsOrigin() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        try await fixture.store.send("Run the tests.", control: origin, to: id)

        #expect(fake.controls == [origin])
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { isControlMessage($0.event) }
        }
        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: id)).records
        #expect(logged.contains { isControlMessage($0.event) })
    }

    @Test("a control send to a stopped session logs the resume notice before the message")
    func resumeNoticeBeforeMessage() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        try exitFirstProcess(fixture)
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { isProcessExit($0.event) }
        }

        try await fixture.store.send("Run the tests.", control: origin, to: id)

        #expect(fixture.launcher.handles.count == 2)
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { isControlMessage($0.event) }
        }
        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: id)).records
        let noticeIndex = try #require(logged.firstIndex { isResumeNotice($0.event) })
        let messageIndex = try #require(logged.firstIndex { isControlMessage($0.event) })
        #expect(noticeIndex < messageIndex)
    }

    @Test("a plain send to a stopped session logs no resume notice")
    func plainSendNoNotice() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        try exitFirstProcess(fixture)
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { isProcessExit($0.event) }
        }

        try await fixture.store.send("Run the tests.", to: id)

        #expect(fixture.launcher.handles.count == 2)
        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: id)).records
        #expect(!logged.contains { isResumeNotice($0.event) })
    }

    @Test("a control send with a matching rule is auto-allowed, as in any turn")
    func controlTurnFollowsRules() async throws {
        let fixture = try makeFixture { project in
            [AutoRule(id: "r1", toolName: "Bash", pattern: "git status", scope: .project(project),
                      createdAt: Date(timeIntervalSince1970: 1_796_379_000))]
        }
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        try await fixture.store.send("Check the repository.", control: origin, to: id)
        fake.emit(.permissionRequest(PermissionRequest(
            id: "p1", toolName: "Bash", toolCallId: "t-p1", input: ["command": .string("git status")])))

        try await fixture.updates.waitUntil { _ in fake.autoAllows.count == 1 }
        #expect(fake.autoAllows == [FakeAgentSession.AutoAllow(requestId: "p1", ruleId: "r1")])
    }

    @Test("a session is found by the pid of its process")
    func sessionFoundByProcessPid() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 4242
        let id = try await fixture.store.create(project: fixture.project, name: nil)

        #expect(await fixture.store.session(forAnyProcessIn: [4242]) == id)
        #expect(await fixture.store.session(forAnyProcessIn: [999]) == nil)
    }

    @Test("a stopped session is not found by its old pid")
    func stoppedSessionNotFoundByOldPid() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 4242
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        try exitFirstProcess(fixture)
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { isProcessExit($0.event) }
        }

        #expect(await fixture.store.session(forAnyProcessIn: [4242]) == nil)
    }

    @Test("the nearest live session of the chain wins when several match")
    func nearestSessionWins() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 111
        let outer = try await fixture.store.create(project: fixture.project, name: nil)
        fixture.launcher.processIDForNextLaunch = 222
        let inner = try await fixture.store.create(project: fixture.project, name: nil)

        // The chain runs from the caller outwards: the first pid that belongs to a session is the nearest.
        #expect(await fixture.store.session(forAnyProcessIn: [222, 111]) == inner)
        #expect(await fixture.store.session(forAnyProcessIn: [111, 222]) == outer)
    }

    private struct SendFailure: Error {}

    @Test("a send that fails leaves the session free for the next message")
    func failedSendFreesTheSession() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.configure(sendError: SendFailure())

        do {
            try await fixture.store.send("first", to: id)
            Issue.record("the first send should fail")
        } catch {}
        fake.configure(sendError: nil)
        // A stuck turn mark would make this one busy.
        try await fixture.store.send("second", to: id)
    }

    @Test("a turn that ends frees the session for the next message")
    func turnEndFreesTheSession() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        try await fixture.store.send("first", to: id)

        fake.emit(.turnEnded(TurnEnd(outcome: .completed)))
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { $0.event.kind == "turnEnded" }
        }

        try await fixture.store.send("second", to: id)
    }

    @Test("an exited process frees the session, and the next message resumes it")
    func processExitFreesTheSession() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        try await fixture.store.send("first", to: id)

        try exitFirstProcess(fixture)
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { isProcessExit($0.event) }
        }

        try await fixture.store.send("second", to: id)
        #expect(fixture.launcher.handles.count == 2)
    }

    @Test("a failed launch frees the session for the next message")
    func launchFailureFreesTheSession() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        try await fixture.store.send("first", to: id)

        fake.emit(.launchFailed(LaunchFailure(message: "the process did not start")))
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { $0.event.kind == "launchFailed" }
        }

        try await fixture.store.send("second", to: id)
    }

    @Test("create with a control origin stores it in the metadata")
    func createStoresOrigin() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }

        let id = try await fixture.store.create(project: fixture.project, name: nil, control: origin)

        #expect(try MetadataFile.read(id, in: fixture.directory).control == origin)
    }

    @Test("snapshots lists every session, ordered by creation time and then by id")
    func snapshotsOrdered() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let first = try await fixture.store.create(project: fixture.project, name: nil)
        let second = try await fixture.store.create(project: fixture.project, name: nil)

        let ids = await fixture.store.snapshots().map(\.id)

        #expect(Set(ids) == [first, second])
        // Both sessions share the fixed clock, so the id decides the order.
        #expect(ids.map(\.description) == ids.map(\.description).sorted())
    }
}
