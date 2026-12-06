import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("SessionControlService", .timeLimit(.minutes(1)))
struct SessionControlServiceTests {
    private struct Fixture {
        /// The scratch folder of the test: it holds `data/` (the data root) and `projects/`.
        let root: URL
        let dataRoot: URL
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
        let dataRoot = root.appending(path: "data", directoryHint: .isDirectory)
        let directory = try SessionDirectory.open(root: dataRoot)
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
            store: store, dataRoot: dataRoot,
            instructions: { _ in nil },
            isTrusted: { _, _ in false },
            home: "/Users/tester",
            ancestry: { [$0] }
        )
        return Fixture(root: root, dataRoot: dataRoot, directory: directory, launcher: launcher, store: store,
                       updates: StreamCollector(store.updates()), service: service)
    }

    /// A second service on the same store, with its own home, instructions, trust and start budget.
    private func makeService(_ fixture: Fixture, home: String = "/Users/tester",
                             instructions: SessionInstructions? = nil, trusted: Bool = false,
                             startsPerMinute: Int = 5) -> SessionControlService {
        SessionControlService(
            store: fixture.store, dataRoot: fixture.dataRoot,
            instructions: { _ in instructions },
            isTrusted: { _, _ in trusted },
            home: home,
            ancestry: { [$0] },
            startsPerMinute: startsPerMinute
        )
    }

    /// A project folder outside the data root, under the scratch folder. Its path is canonical, as the store records it.
    private func makeProject(_ fixture: Fixture, _ name: String) throws -> Project {
        let url = fixture.root.appending(path: "projects/\(name)", directoryHint: .isDirectory)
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

    // MARK: - start

    private func started(_ response: ControlResponse) -> (summary: ControlSessionSummary, use: InstructionsUse)? {
        if case .ok(.started(let summary, let use)) = response { return (summary, use) }
        return nil
    }

    @Test("start gives the same launch request as a direct create")
    func startSameAsDirectCreate() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        _ = try await fixture.store.create(project: project, name: nil)

        let response = await fixture.service.handle(
            .start(ControlStart(project: project.path)), from: peer())

        #expect(started(response) != nil)
        let requests = fixture.launcher.requests
        #expect(requests.count == 2)
        #expect(requests[1].project == requests[0].project)
        #expect(requests[1].model == requests[0].model)
        #expect(requests[1].appendSystemPromptFile == requests[0].appendSystemPromptFile)
    }

    @Test("a protected folder is refused")
    func protectedFolderRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let downloads = fixture.root.appending(path: "Downloads/work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let service = makeService(fixture, home: fixture.root.path(percentEncoded: false))

        let response = await service.handle(.start(ControlStart(project: downloads.path(percentEncoded: false))), from: peer())

        #expect(failureCode(response) == .protectedProject)
    }

    @Test("a folder inside the data root is refused")
    func dataRootRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let inside = fixture.dataRoot.appending(path: "sub", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)

        let response = await fixture.service.handle(.start(ControlStart(project: inside.path(percentEncoded: false))), from: peer())

        #expect(failureCode(response) == .protectedProject)
    }

    @Test("a missing or relative project is refused")
    func missingOrRelativeRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }

        let missing = await fixture.service.handle(.start(ControlStart(project: "/nonexistent/amw-p6")), from: peer())
        let relative = await fixture.service.handle(.start(ControlStart(project: "relative/folder")), from: peer())

        #expect(failureCode(missing) == .invalidProject)
        #expect(failureCode(relative) == .invalidProject)
    }

    @Test("a symlinked project path is canonicalized")
    func symlinkCanonicalized() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let target = try makeProject(fixture, "real")
        let link = fixture.root.appending(path: "projects/link").path(percentEncoded: false)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target.path)

        let response = await fixture.service.handle(.start(ControlStart(project: link)), from: peer())

        #expect(started(response)?.summary.project == target.path)
    }

    @Test("an untrusted project starts without instructions and reports notTrusted")
    func untrustedStartsWithoutInstructions() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        let service = makeService(fixture, instructions: SessionInstructions(text: "Be brief.", digest: "d1"), trusted: false)

        let response = await service.handle(.start(ControlStart(project: project.path)), from: peer())

        #expect(started(response)?.use == .notTrusted)
        #expect(fixture.launcher.requests.last?.appendSystemPromptFile == nil)
    }

    @Test("a trusted project passes the same prompt file as the UI path")
    func trustedPassesPromptFile() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        let service = makeService(fixture, instructions: SessionInstructions(text: "Be brief.", digest: "d1"), trusted: true)

        let response = await service.handle(.start(ControlStart(project: project.path)), from: peer())

        #expect(started(response)?.use == .applied)
        #expect(fixture.launcher.requests.last?.appendSystemPromptFile != nil)
    }

    @Test("start never writes the trust file")
    func startNeverWritesTrust() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        let service = makeService(fixture, instructions: SessionInstructions(text: "Be brief.", digest: "d1"), trusted: false)

        _ = await service.handle(.start(ControlStart(project: project.path)), from: peer())

        let trustFile = fixture.dataRoot.appending(path: "project-trust.json").path(percentEncoded: false)
        #expect(!FileManager.default.fileExists(atPath: trustFile))
    }

    @Test("the sixth start within a minute is rate limited")
    func sixthStartRateLimited() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")

        var responses: [ControlResponse] = []
        for _ in 0..<6 {
            responses.append(await fixture.service.handle(.start(ControlStart(project: project.path)), from: peer()))
        }

        #expect(responses.prefix(5).allSatisfy { started($0) != nil })
        #expect(failureCode(responses[5]) == .rateLimited)
    }

    @Test("a name with a line break is invalidName")
    func nameWithLineBreakRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")

        let response = await fixture.service.handle(
            .start(ControlStart(project: project.path, name: "first\nsecond")), from: peer())

        #expect(failureCode(response) == .invalidName)
    }

    @Test("a hosted caller cannot start in another project")
    func hostedCallerCannotStartElsewhere() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 4242
        _ = try await fixture.store.create(project: try makeProject(fixture, "a"), name: nil)
        let other = try makeProject(fixture, "b")

        let response = await fixture.service.handle(.start(ControlStart(project: other.path)), from: peer(pid: 4242))

        #expect(failureCode(response) == .crossProject)
    }

    @Test("a hosted caller gets crossProject for a path that does not exist, an outside caller invalidProject")
    func hostedCallerLearnsNothingAboutPaths() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 4242
        _ = try await fixture.store.create(project: try makeProject(fixture, "a"), name: nil)

        let hosted = await fixture.service.handle(.start(ControlStart(project: "/nonexistent/amw-p6")), from: peer(pid: 4242))
        let outside = await fixture.service.handle(.start(ControlStart(project: "/nonexistent/amw-p6")), from: peer(pid: 999))

        #expect(failureCode(hosted) == .crossProject)
        #expect(failureCode(outside) == .invalidProject)
    }

    // MARK: - send

    private func sent(_ response: ControlResponse) -> Bool? {
        if case .ok(.sent(_, let resumed)) = response { return resumed }
        return nil
    }

    /// Waits until the snapshot of the session satisfies `condition`, for at most about five seconds.
    private func waitForSnapshot(_ fixture: Fixture, _ id: SessionID, _ condition: (SessionSnapshot) -> Bool) async throws {
        for _ in 0..<500 {
            if let snapshot = await fixture.store.snapshots().first(where: { $0.id == id }), condition(snapshot) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("send to an unknown session is unknownSession")
    func sendUnknown() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }

        let response = await fixture.service.handle(.send(ControlSend(session: SessionID(), text: "hi")), from: peer())

        #expect(failureCode(response) == .unknownSession)
    }

    @Test("send while a permission is pending is sessionBusy, and nothing is answered")
    func sendWhilePendingIsBusy() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.permissionRequest(PermissionRequest(
            id: "p1", toolName: "Bash", toolCallId: "t-p1", input: ["command": .string("rm -rf /")])))
        try await waitForSnapshot(fixture, id) { !$0.pendingRequests.isEmpty }

        let response = await fixture.service.handle(.send(ControlSend(session: id, text: "hi")), from: peer())

        #expect(failureCode(response) == .sessionBusy)
        #expect(fake.responses.isEmpty)
        #expect(fake.autoAllows.isEmpty)
    }

    @Test("send to a stopped session resumes it")
    func sendResumes() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)
        let first = try #require(fixture.launcher.handles.first)
        first.emit(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: false, stopStage: nil)))
        try await waitForSnapshot(fixture, id) { !$0.hasLiveProcess }

        let response = await fixture.service.handle(.send(ControlSend(session: id, text: "hi")), from: peer())

        #expect(sent(response) == true)
        #expect(fixture.launcher.handles.count == 2)
    }

    @Test("a slash text is sent unchanged without a skill")
    func slashTextUnchanged() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        let response = await fixture.service.handle(.send(ControlSend(session: id, text: "/review a.swift")), from: peer())

        #expect(sent(response) == false)
        #expect(fake.prompts == ["/review a.swift"])
        #expect(fake.skills == [nil])
    }

    @Test("text over 64 KiB is refused")
    func textTooLongRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)
        let text = String(repeating: "a", count: ControlProtocol.maxTextBytes + 1)

        let response = await fixture.service.handle(.send(ControlSend(session: id, text: text)), from: peer())

        #expect(failureCode(response) == .textTooLong)
    }

    @Test("empty text is refused")
    func emptyTextRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)

        let response = await fixture.service.handle(.send(ControlSend(session: id, text: "  \n ")), from: peer())

        #expect(failureCode(response) == .emptyText)
    }

    @Test("a session cannot send to itself")
    func sessionCannotSendToItself() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 4242
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)

        let response = await fixture.service.handle(.send(ControlSend(session: id, text: "hi")), from: peer(pid: 4242))

        #expect(failureCode(response) == .selfTarget)
    }

    @Test("a send from another session of the same project carries callerSession")
    func sendFromSiblingCarriesCaller() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        fixture.launcher.processIDForNextLaunch = 4242
        let caller = try await fixture.store.create(project: project, name: nil)
        fixture.launcher.processIDForNextLaunch = 5151
        let target = try await fixture.store.create(project: project, name: nil)
        let fake = try #require(fixture.launcher.handles.last)

        let response = await fixture.service.handle(.send(ControlSend(session: target, text: "hi")), from: peer(pid: 4242))

        #expect(sent(response) == false)
        #expect(fake.controls == [ControlOrigin(callerSession: caller)])
    }

    @Test("a hosted caller cannot send to another project")
    func hostedCallerCannotSendElsewhere() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 4242
        _ = try await fixture.store.create(project: try makeProject(fixture, "a"), name: nil)
        fixture.launcher.processIDForNextLaunch = 5151
        let other = try await fixture.store.create(project: try makeProject(fixture, "b"), name: nil)

        let response = await fixture.service.handle(.send(ControlSend(session: other, text: "hi")), from: peer(pid: 4242))

        #expect(failureCode(response) == .crossProject)
    }
}
