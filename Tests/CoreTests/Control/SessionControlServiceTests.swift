import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("SessionControlService", .timeLimit(.minutes(1)))
struct SessionControlServiceTests {
    private struct Fixture {
        let root: URL
        let directory: SessionDirectory
        let launcher: FakeLauncher
        let store: SessionStore
        let updates: StreamCollector<SessionUpdate>
        let service: SessionControlService
    }

    /// A store and a service on a new scratch folder, without rules. Process ids are taken from the fake launcher; the
    /// ancestry of a peer is its own pid, so a peer whose pid is a session's process is that session's caller.
    private func makeFixture() throws -> Fixture {
        let root = try StorageTestSupport.makeScratchFolder()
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
            rules: nil,
            autoAllowTimeout: .seconds(5)
        )
        let service = SessionControlService(
            store: store, dataRoot: root,
            instructions: { _ in nil },
            isTrusted: { _, _ in false },
            home: "/Users/tester",
            ancestry: { [$0] }
        )
        return Fixture(root: root, directory: directory, launcher: launcher, store: store,
                       updates: StreamCollector(store.updates()), service: service)
    }

    /// A project folder inside the fixture root. Its path is canonical, as the store records it.
    private func makeProject(_ fixture: Fixture, _ name: String) throws -> Project {
        let url = fixture.root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return Project(directory: url)
    }

    /// A peer of this test process with the given pid, as the socket would report it.
    private func peer(pid: pid_t? = nil) -> ControlPeer {
        ControlPeer(uid: getuid(), pid: pid)
    }

    private func records(_ updates: [SessionUpdate], of id: SessionID) -> [AgentEventRecord] {
        updates.compactMap { update in
            if case .record(let recordId, _, let record) = update, recordId == id { return record }
            return nil
        }
    }

    private func summaries(_ response: ControlResponse) -> [ControlSessionSummary] {
        if case .ok(.sessions(let list)) = response { return list }
        return []
    }

    private func records(_ response: ControlResponse) -> [AgentEventRecord] {
        if case .ok(.records(_, let list, _, _)) = response { return list }
        return []
    }

    private func failureCode(_ response: ControlResponse) -> ControlErrorCode? {
        if case .failure(let error) = response { return error.code }
        return nil
    }

    // MARK: - list

    @Test("list returns summaries without request contents")
    func listSummaries() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: "Refactor")

        let list = summaries(await fixture.service.handle(.list, from: peer()))

        #expect(list.map(\.id) == [id])
        #expect(list.first?.name == "Refactor")
        #expect(list.first?.pendingRequests == 0)
    }

    @Test("a hosted caller lists only sessions of its own project")
    func hostedCallerListsOwnProject() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 4242
        let mine = try await fixture.store.create(project: try makeProject(fixture, "a"), name: nil)
        fixture.launcher.processIDForNextLaunch = 5151
        _ = try await fixture.store.create(project: try makeProject(fixture, "b"), name: nil)

        let list = summaries(await fixture.service.handle(.list, from: peer(pid: 4242)))

        #expect(list.map(\.id) == [mine])
    }

    @Test("an outside caller lists every session")
    func outsideCallerListsAll() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 4242
        _ = try await fixture.store.create(project: try makeProject(fixture, "a"), name: nil)
        fixture.launcher.processIDForNextLaunch = 5151
        _ = try await fixture.store.create(project: try makeProject(fixture, "b"), name: nil)

        let list = summaries(await fixture.service.handle(.list, from: peer(pid: 999)))

        #expect(list.count == 2)
    }

    // MARK: - read

    @Test("read returns the filtered tail in log format")
    func readFilteredTail() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.assistantText(AssistantText(text: "the answer")))
        fake.emit(.thinking(Thinking(text: "hmm")))
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { if case .thinking = $0.event { true } else { false } }
        }

        let response = await fixture.service.handle(.read(ControlRead(session: id, tail: 1)), from: peer())

        #expect(records(response).map { $0.event.kind } == ["assistantText"])
    }

    @Test("read with all includes stderr and thinking")
    func readWithAll() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.thinking(Thinking(text: "hmm")))
        fake.emit(.stderr(StderrLine(text: "warn")))
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { if case .stderr = $0.event { true } else { false } }
        }

        let response = await fixture.service.handle(.read(ControlRead(session: id, includeAll: true)), from: peer())

        #expect(records(response).map { $0.event.kind }.contains("thinking"))
        #expect(records(response).map { $0.event.kind }.contains("stderr"))
    }

    @Test("read of an unknown session is unknownSession")
    func readUnknown() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }

        let response = await fixture.service.handle(.read(ControlRead(session: SessionID())), from: peer())

        #expect(failureCode(response) == .unknownSession)
    }

    @Test("read keeps the turn-end marker")
    func readKeepsTurnEndMarker() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.turnEnded(TurnEnd(outcome: .completed)))
        var attempts = 0
        while await fixture.store.snapshots().first(where: { $0.id == id })?.status != .needsYou(.turnEnded), attempts < 500 {
            attempts += 1
            try await Task.sleep(for: .milliseconds(10))
        }

        _ = await fixture.service.handle(.read(ControlRead(session: id)), from: peer())

        #expect(await fixture.store.snapshots().first { $0.id == id }?.status == .needsYou(.turnEnded))
    }

    @Test("a hosted caller cannot read another project")
    func hostedCallerCannotReadOtherProject() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 4242
        _ = try await fixture.store.create(project: try makeProject(fixture, "a"), name: nil)
        fixture.launcher.processIDForNextLaunch = 5151
        let other = try await fixture.store.create(project: try makeProject(fixture, "b"), name: nil)

        let response = await fixture.service.handle(.read(ControlRead(session: other)), from: peer(pid: 4242))

        #expect(failureCode(response) == .crossProject)
    }
}
