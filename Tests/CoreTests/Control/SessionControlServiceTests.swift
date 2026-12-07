import Darwin
import Foundation
import Synchronization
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
                             startsPerMinute: Int = 5, sendsPerMinute: Int = 30,
                             now: @escaping @Sendable () -> Date = { Date() }) -> SessionControlService {
        SessionControlService(
            store: fixture.store, dataRoot: fixture.dataRoot,
            instructions: { _ in instructions },
            isTrusted: { _, _ in trusted },
            home: home,
            now: now,
            ancestry: { [$0] },
            startsPerMinute: startsPerMinute,
            sendsPerMinute: sendsPerMinute
        )
    }

    /// A clock the test can move forward. A class, so the escaping `now` closure can share it.
    private final class TestClock: Sendable {
        let current = Mutex(Date(timeIntervalSince1970: 1_796_379_330))
        func advance(by seconds: Double) {
            current.withLock { $0 = $0.addingTimeInterval(seconds) }
        }
        var now: Date { current.withLock { $0 } }
    }

    /// A project folder outside the data root, under the scratch folder. Its path is canonical, as the store records it.
    private func makeProject(_ fixture: Fixture, _ name: String) throws -> Project {
        let url = fixture.root.appending(path: "projects/\(name)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return Project(directory: url)
    }

    /// A peer of this test process with the given pid, as the socket would report it. The default is this process: a
    /// caller with a known pid that is no session's process is an outside caller. A nil pid is an unidentified caller,
    /// which reaches nothing (see `unidentifiedCallerReachesNothing`).
    private func peer(pid: pid_t? = getpid()) -> ControlPeer {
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
        try await waitForSnapshot(fixture, id) { $0.status == .needsYou(.turnEnded) }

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

        // #require, not #expect: an index into a short array would trap and take the whole test process with it.
        try #require(started(response) != nil, "start gave \(response)")
        let requests = fixture.launcher.requests
        try #require(requests.count == 2, "launches recorded: \(requests.count), start gave \(response)")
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

    @Test("ten starts that arrive together: exactly five are accepted")
    func concurrentStartsShareTheBudget() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        let service = fixture.service
        let path = project.path
        let caller = peer()

        let responses = await withTaskGroup(of: ControlResponse.self) { group in
            for _ in 0..<10 {
                group.addTask { await service.handle(.start(ControlStart(project: path)), from: caller) }
            }
            var collected: [ControlResponse] = []
            for await response in group { collected.append(response) }
            return collected
        }

        #expect(responses.filter { started($0) != nil }.count == 5)
        #expect(responses.filter { failureCode($0) == .rateLimited }.count == 5)
    }

    @Test("a start that fails before it creates anything gives its slot back")
    func failedStartGivesBackItsSlot() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        let service = makeService(fixture, startsPerMinute: 1)
        // The session log cannot be created while the sessions folder is read-only, so the create fails.
        let folder = fixture.directory.logURL(for: SessionID()).deletingLastPathComponent().path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }

        let failed = await service.handle(.start(ControlStart(project: project.path)), from: peer())
        #expect(failureCode(failed) == .storage, "start gave \(failed)")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        let retried = await service.handle(.start(ControlStart(project: project.path)), from: peer())
        #expect(started(retried) != nil, "the retry was refused: \(retried)")
    }

    @Test("a name of 120 characters is accepted and 121 is refused")
    func nameLengthBoundary() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        let service = makeService(fixture, startsPerMinute: 100)

        let atLimit = await service.handle(
            .start(ControlStart(project: project.path, name: String(repeating: "a", count: 120))), from: peer())
        let overLimit = await service.handle(
            .start(ControlStart(project: project.path, name: String(repeating: "a", count: 121))), from: peer())

        #expect(started(atLimit) != nil, "120 characters gave \(atLimit)")
        #expect(failureCode(overLimit) == .invalidName)
    }

    @Test("a name of 120 characters that is over 480 bytes with combining marks is refused")
    func nameByteCapCountsScalars() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        let service = makeService(fixture, startsPerMinute: 100)
        // Each cluster is one "a" with ten combining accents: 120 characters, 1210 scalars, far over the byte cap.
        let heavy = String(repeating: "a" + String(repeating: "\u{0301}", count: 10), count: 120)

        let response = await service.handle(.start(ControlStart(project: project.path, name: heavy)), from: peer())

        #expect(failureCode(response) == .invalidName)
    }

    @Test("a name of 120 two-byte characters is under the byte cap and accepted")
    func nameWithinByteCapAccepted() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        let service = makeService(fixture, startsPerMinute: 100)

        let response = await service.handle(
            .start(ControlStart(project: project.path, name: String(repeating: "é", count: 120))), from: peer())

        #expect(started(response) != nil, "120 two-byte characters gave \(response)")
    }

    @Test("messages are limited per minute and a refused one gives no slot")
    func sendRateLimited() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")
        let service = makeService(fixture, sendsPerMinute: 2)
        // One message per session: a second message to the same session would be busy, not rate limited.
        var ids: [SessionID] = []
        for _ in 0..<3 {
            ids.append(try await fixture.store.create(project: project, name: nil))
        }

        var responses: [ControlResponse] = []
        for id in ids {
            responses.append(await service.handle(.send(ControlSend(session: id, text: "hi")), from: peer()))
        }

        #expect(sent(responses[0]) != nil && sent(responses[1]) != nil)
        #expect(failureCode(responses[2]) == .rateLimited)
    }

    @Test("a hosted caller whose own project is unknown reaches no project")
    func callerWithoutProjectReachesNothing() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let caller = SessionControlService.Caller(session: SessionID(), project: nil)

        #expect(!fixture.service.mayAccess(project: "/any/project", from: caller))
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

    /// Waits until the snapshot of the session satisfies `condition`, for at most about five seconds. A state that is
    /// never reached fails the test: the wait must not end silently.
    private func waitForSnapshot(_ fixture: Fixture, _ id: SessionID, _ condition: (SessionSnapshot) -> Bool) async throws {
        for _ in 0..<500 {
            if let snapshot = await fixture.store.snapshots().first(where: { $0.id == id }), condition(snapshot) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the session did not reach the expected state within five seconds")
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
    func slashTextNotExpanded() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        let response = await fixture.service.handle(.send(ControlSend(session: id, text: "/review a.swift")), from: peer())

        #expect(sent(response) == false, "send gave \(response)")
        // The slash text is sent as text, labelled as a control message: it is no command for the composer (R8).
        #expect(fake.prompts == ["[Message via Sylvr ctl, not from the user]\n/review a.swift"])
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

    @Test("a peer without a pid reaches no project, even when a session exists")
    func unidentifiedCallerReachesNothing() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "a")
        let id = try await fixture.store.create(project: project, name: nil)

        let list = summaries(await fixture.service.handle(.list, from: peer(pid: nil)))
        let read = await fixture.service.handle(.read(ControlRead(session: id)), from: peer(pid: nil))
        let start = await fixture.service.handle(.start(ControlStart(project: project.path)), from: peer(pid: nil))
        let send = await fixture.service.handle(.send(ControlSend(session: id, text: "hi")), from: peer(pid: nil))

        #expect(list.isEmpty)
        #expect(failureCode(read) == .crossProject)
        #expect(failureCode(start) == .crossProject)
        #expect(failureCode(send) == .crossProject)
    }

    @Test("a chain read at accept time is used even when the peer has exited since")
    func acceptTimeChainIsUsed() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "a")
        fixture.launcher.processIDForNextLaunch = 4242
        let mine = try await fixture.store.create(project: project, name: nil)
        // The service's own ancestry reader would find nothing for this pid. The chain from accept time names the session.
        let gone = ControlPeer(uid: getuid(), pid: 9999, ancestry: [9999, 4242])
        let service = makeService(fixture)

        let list = summaries(await service.handle(.list, from: gone))

        #expect(list.map(\.id) == [mine])
    }

    @Test("the data volume alias of the data root is protected (R12)")
    func dataVolumeAliasOfDataRootIsProtected() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        // The canonical path (realpath, as the service compares it), with the data volume prefix in front of it.
        let canonical = Project(directory: fixture.dataRoot).path
        let alias = "/System/Volumes/Data" + canonical

        let response = await fixture.service.handle(.start(ControlStart(project: alias)), from: peer())

        #expect(failureCode(response) == .protectedProject)
    }

    // MARK: - Hosted callers: positive paths (R11, R16)

    @Test("a hosted caller reads and lists its own session")
    func hostedCallerReadsOwnSession() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.processIDForNextLaunch = 4242
        let mine = try await fixture.store.create(project: try makeProject(fixture, "a"), name: nil)

        let read = await fixture.service.handle(.read(ControlRead(session: mine)), from: peer(pid: 4242))
        let list = summaries(await fixture.service.handle(.list, from: peer(pid: 4242)))

        #expect(sent(read) == nil)
        if case .ok(.records) = read {} else { Issue.record("a hosted caller could not read its own session") }
        #expect(list.map(\.id) == [mine])
    }

    @Test("a session started by a hosted caller in its own project records the caller")
    func hostedStartRecordsCaller() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "a")
        fixture.launcher.processIDForNextLaunch = 4242
        let mine = try await fixture.store.create(project: project, name: nil)

        let response = await fixture.service.handle(.start(ControlStart(project: project.path)), from: peer(pid: 4242))

        #expect(started(response)?.summary.control == ControlOrigin(callerSession: mine))
    }

    // MARK: - Send race and the busy rules (R14)

    @Test("two sends that arrive together: one is sent, the other is busy")
    func concurrentSendsOneBusy() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: try makeProject(fixture, "app"), name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        async let first = fixture.service.handle(.send(ControlSend(session: id, text: "one")), from: peer())
        async let second = fixture.service.handle(.send(ControlSend(session: id, text: "two")), from: peer())
        let results = await [first, second]

        #expect(results.filter { sent($0) != nil }.count == 1)
        #expect(results.filter { failureCode($0) == .sessionBusy }.count == 1)
        #expect(fake.prompts.count == 1)
    }

    private func snapshot(status: SessionStatus, resumable: Bool) -> SessionSnapshot {
        let metadata = SessionMetadata(
            name: "S", project: Project(directory: URL(filePath: "/private/tmp/amw-busy", directoryHint: .isDirectory)),
            agentKind: .claude, cliSessionId: resumable ? "cli-1" : nil, pendingCliSessionId: nil,
            status: status, createdAt: Date(timeIntervalSince1970: 0)
        )
        return SessionSnapshot(metadata: metadata, status: status, pendingRequests: [],
                               usedFallbackShell: false, hasLiveProcess: false)
    }

    @Test("states where a message is busy", arguments: [
        SessionStatus.running, .stopping, .needsYou(.permission), .needsYou(.question),
    ])
    func busyStates(status: SessionStatus) throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        #expect(throws: ControlError.self) {
            try fixture.service.checkCanTakeInput(snapshot(status: status, resumable: true))
        }
    }

    @Test("states where a message may be sent", arguments: [
        SessionStatus.starting, .idle, .needsYou(.turnEnded),
    ])
    func idleStates(status: SessionStatus) throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        try fixture.service.checkCanTakeInput(snapshot(status: status, resumable: true))
    }

    @Test("a stopped or crashed session without a CLI id is notResumable, one with an id may resume")
    func resumableStates() throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        for status in [SessionStatus.stopped, .needsYou(.crashed), .needsYou(.error)] {
            do {
                try fixture.service.checkCanTakeInput(snapshot(status: status, resumable: false))
                Issue.record("\(status) without a CLI id was accepted")
            } catch {
                #expect(error.code == .notResumable)
            }
            try fixture.service.checkCanTakeInput(snapshot(status: status, resumable: true))
        }
    }

    // MARK: - Rate window (R10)

    @Test("a start is allowed again after the minute, and a refused start does not use the budget")
    func rateWindow() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let clock = TestClock()
        let service = makeService(fixture, startsPerMinute: 1, now: { clock.now })
        let project = try makeProject(fixture, "app")

        let refusedFirst = await service.handle(.start(ControlStart(project: "/nonexistent/amw-p6")), from: peer())
        let first = await service.handle(.start(ControlStart(project: project.path)), from: peer())
        let second = await service.handle(.start(ControlStart(project: project.path)), from: peer())
        clock.advance(by: 61)
        let third = await service.handle(.start(ControlStart(project: project.path)), from: peer())

        #expect(failureCode(refusedFirst) == .invalidProject)
        #expect(started(first) != nil)
        #expect(failureCode(second) == .rateLimited)
        #expect(started(third) != nil)
    }

    // MARK: - Names (L2)

    @Test("a name with a bidi override or a Unicode line separator is invalidName")
    func namesWithInvisibleSeparatorsRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let project = try makeProject(fixture, "app")

        for name in ["a\u{202E}b", "a\u{2028}b", "a\u{200B}b"] {
            let response = await fixture.service.handle(.start(ControlStart(project: project.path, name: name)), from: peer())
            #expect(failureCode(response) == .invalidName)
        }
    }

    // MARK: - Protected folders and the data root, variants (R12, gap 9)

    @Test("the data root itself is refused")
    func dataRootItselfRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }

        let response = await fixture.service.handle(
            .start(ControlStart(project: fixture.dataRoot.path(percentEncoded: false))), from: peer())

        #expect(failureCode(response) == .protectedProject)
    }

    @Test("a sibling of the data root is not refused")
    func siblingOfDataRootAllowed() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let sibling = fixture.root.appending(path: "data-other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)

        let response = await fixture.service.handle(
            .start(ControlStart(project: sibling.path(percentEncoded: false))), from: peer())

        #expect(started(response) != nil)
    }

    @Test("a regular file is not a project")
    func regularFileIsNotProject() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let file = fixture.root.appending(path: "notes.txt")
        try Data("x".utf8).write(to: file)

        let response = await fixture.service.handle(
            .start(ControlStart(project: file.path(percentEncoded: false))), from: peer())

        #expect(failureCode(response) == .invalidProject)
    }

    @Test("a symlink into a protected folder is refused")
    func symlinkIntoProtectedRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let downloads = fixture.root.appending(path: "Downloads/work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let link = fixture.root.appending(path: "projects/link").path(percentEncoded: false)
        try FileManager.default.createDirectory(
            at: fixture.root.appending(path: "projects", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: downloads.path(percentEncoded: false))
        let service = makeService(fixture, home: fixture.root.path(percentEncoded: false))

        let response = await service.handle(.start(ControlStart(project: link)), from: peer())

        #expect(failureCode(response) == .protectedProject)
    }

    @Test("a case variant of a protected folder is refused (case-insensitive volume)")
    func caseVariantOfProtectedRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let downloads = fixture.root.appending(path: "Downloads/work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let variant = fixture.root.appending(path: "downloads/work", directoryHint: .isDirectory).path(percentEncoded: false)
        let service = makeService(fixture, home: fixture.root.path(percentEncoded: false))

        let response = await service.handle(.start(ControlStart(project: variant)), from: peer())

        #expect(failureCode(response) == .protectedProject)
    }
}
