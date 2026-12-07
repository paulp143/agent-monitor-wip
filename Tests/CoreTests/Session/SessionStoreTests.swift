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
    private func makeFixture(environment: [String: String] = [:], deleteWaitTimeout: Duration = .seconds(10)) throws -> Fixture {
        let root = try StorageTestSupport.makeScratchFolder()
        let directory = try SessionDirectory.open(root: root)
        let launcher = FakeLauncher()
        // A fixed whole-second clock: the log stores milliseconds, so equality after a reload needs exact values.
        let store = SessionStore(
            directory: directory,
            launcher: launcher,
            redactor: CredentialRedactor(environment: environment),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            deleteWaitTimeout: deleteWaitTimeout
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

    @Test("a launch failure that names a proxy URL with credentials is stored and published redacted")
    func launchFailureRedacted() async throws {
        let fixture = try makeFixture(environment: ["HTTPS_PROXY": "http://bob:pass-word@proxy.example:3128"])
        defer { StorageTestSupport.remove(fixture.root) }
        fixture.launcher.failNextLaunch(with: FakeLauncher.DescribedLaunchError(
            description: "proxy http://bob:pass-word@proxy.example:3128 refused the connection"
        ))

        let id = try await fixture.store.create(project: fixture.project, name: nil)

        let expected = AgentEvent.launchFailed(LaunchFailure(
            message: "Claude could not be started: proxy http://<redacted>@proxy.example:3128 refused the connection"
        ))
        try await fixture.updates.waitUntil { !self.records($0, of: id).isEmpty }
        #expect(records(fixture.updates.snapshot, of: id).map(\.record.event) == [expected])
        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: id)).records
        #expect(logged.map(\.event) == [expected])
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

    @Test("a failed log append publishes host.logWriteFailed, keeps the session running, and still increases the sequence")
    func logWriteFailureKeepsRunning() async throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let launcher = FakeLauncher()
        // Every write(2) fails with EIO, so each append is refused.
        let store = SessionStore(
            directory: directory,
            launcher: launcher,
            redactor: CredentialRedactor(environment: [:]),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            openLog: { url throws(StorageError) in try SessionLogWriter(url: url, rawWrite: { _, _ in -Int(EIO) }) }
        )
        let updates = StreamCollector<SessionUpdate>(store.updates())
        defer { updates.cancel() }
        let project = Project(directory: root)
        let id = try await store.create(project: project, name: nil)
        let fake = try #require(launcher.handles.first)

        fake.emit(.sessionInfo(SessionInfo()))
        fake.emit(.turnEnded(TurnEnd(outcome: .completed)))
        try await updates.waitUntil { collected in
            collected.contains { update in
                if case .snapshot(let snapshot) = update { snapshot.status == .needsYou(.turnEnded) } else { false }
            }
        }

        let published = records(updates.snapshot, of: id)
        let warnings = published.filter { $0.record.event.kind == "hostNotice" }
        #expect(!warnings.isEmpty)
        #expect(warnings.allSatisfy { warning in
            if case .hostNotice(let error) = warning.record.event { error.code == "host.logWriteFailed" } else { false }
        })
        #expect(published.map { $0.sequence } == Array(1...published.count))
        #expect(fake.stopCalls == 0)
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

    /// Writes a metadata file for a session that an earlier app run left behind.
    private func writeLeftover(_ fixture: Fixture, status: SessionStatus, cliSessionId: String? = nil,
                               pendingCliSessionId: String? = nil) throws -> SessionID {
        let metadata = SessionMetadata(
            project: fixture.project, agentKind: .claude, cliSessionId: cliSessionId,
            pendingCliSessionId: pendingCliSessionId, status: status,
            createdAt: Date(timeIntervalSince1970: 1_796_379_330)
        )
        try MetadataFile.write(metadata, in: fixture.directory)
        return metadata.id
    }

    @Test("restore maps running to stopped and keeps crashed")
    func restoreMapsStatuses() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let running = try writeLeftover(fixture, status: .running, cliSessionId: "cli-r")
        let crashed = try writeLeftover(fixture, status: .needsYou(.crashed), cliSessionId: "cli-c")

        let snapshots = try await fixture.store.restore()

        #expect(Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0.status) }) == [
            running: .stopped,
            crashed: .needsYou(.crashed),
        ])
        #expect(fixture.launcher.requests.isEmpty)
    }

    @Test("restore skips a metadata file whose id differs from its name")
    func restoreSkipsMismatchedId() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let original = try writeLeftover(fixture, status: .stopped, cliSessionId: "cli-1")
        let other = SessionID()
        try FileManager.default.copyItem(
            at: fixture.directory.metadataURL(for: original), to: fixture.directory.metadataURL(for: other)
        )

        let snapshots = try await fixture.store.restore()

        #expect(snapshots.map(\.id) == [original])
    }

    @Test("an orphan log without metadata does not block restore")
    func orphanLogDoesNotBlockRestore() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let kept = try writeLeftover(fixture, status: .stopped, cliSessionId: "cli-1")
        let orphan = SessionID()
        #expect(FileManager.default.createFile(atPath: fixture.directory.logURL(for: orphan).path(percentEncoded: false), contents: Data()))

        let snapshots = try await fixture.store.restore()

        #expect(snapshots.map(\.id) == [kept])
        #expect(await fixture.store.skippedOnRestore == 1)
    }

    @Test("an undecodable metadata file does not block the others")
    func undecodableMetadataDoesNotBlock() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let kept = try writeLeftover(fixture, status: .stopped, cliSessionId: "cli-1")
        let broken = SessionID()
        try Data("{ not json".utf8).write(to: fixture.directory.metadataURL(for: broken))

        let snapshots = try await fixture.store.restore()

        #expect(snapshots.map(\.id) == [kept])
        #expect(await fixture.store.skippedOnRestore == 1)
    }

    @Test("resume without any cli id throws notResumable")
    func resumeWithoutIdIsNotResumable() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try writeLeftover(fixture, status: .stopped)
        _ = try await fixture.store.restore()

        await #expect(throws: SessionStoreError.notResumable(id)) {
            try await fixture.store.resume(id)
        }
    }

    @Test("stopAll ends all sessions stopped")
    func stopAllStopsEverything() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let first = try await fixture.store.create(project: fixture.project, name: "one")
        let second = try await fixture.store.create(project: fixture.project, name: "two")
        for handle in fixture.launcher.handles {
            handle.configure(exitOnStop: true)
        }

        await fixture.store.stopAll(timeout: .seconds(10))

        #expect(try MetadataFile.read(first, in: fixture.directory).status == .stopped)
        #expect(try MetadataFile.read(second, in: fixture.directory).status == .stopped)
    }

    @Test("stopAll returns only after processExited and metadata are persisted")
    func stopAllWaitsForPersistence() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.configure(exitOnStop: true)

        await fixture.store.stopAll(timeout: .seconds(10))

        #expect(fake.stopCalls == 1)
        let contents = try SessionLogReader.read(url: fixture.directory.logURL(for: id))
        #expect(contents.records.contains { $0.event.kind == "processExited" })
        #expect(try MetadataFile.read(id, in: fixture.directory).status == .stopped)
    }

    @Test("stopAll returns after the timeout")
    func stopAllTimesOut() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        _ = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        await fixture.store.stopAll(timeout: .milliseconds(200))

        #expect(fake.stopCalls == 1)
    }

    @Test("rename persists the name")
    func renamePersists() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: "Old")

        try await fixture.store.rename(id, to: "Renamed")

        #expect(try MetadataFile.read(id, in: fixture.directory).name == "Renamed")
    }

    /// The last snapshot published for a session.
    private func latestSnapshot(_ updates: [SessionUpdate], of id: SessionID) -> SessionSnapshot? {
        for update in updates.reversed() {
            if case .snapshot(let snapshot) = update, snapshot.id == id {
                return snapshot
            }
        }
        return nil
    }

    @Test("a live process that reports an error is still live")
    func liveProcessWithErrorIsLive() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        fake.emit(.agentError(AgentError(message: "model failed")))
        try await fixture.updates.waitUntil { self.latestSnapshot($0, of: id)?.status == .needsYou(.error) }

        let snapshot = try #require(latestSnapshot(fixture.updates.snapshot, of: id))
        #expect(snapshot.status == .needsYou(.error))
        #expect(snapshot.hasLiveProcess)
    }

    @Test("a session without a process after the process exited is not live")
    func exitedProcessIsNotLive() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        fake.emit(.agentError(AgentError(message: "model failed")))
        fake.emit(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: .closeStdin)))
        try await fixture.updates.waitUntil { self.latestSnapshot($0, of: id)?.hasLiveProcess == false }

        let snapshot = try #require(latestSnapshot(fixture.updates.snapshot, of: id))
        #expect(!snapshot.hasLiveProcess)
    }

    /// Stops the process of `id` and waits until the session reports `stopped`.
    private func stopSession(_ fixture: Fixture, _ id: SessionID) async throws {
        let fake = try #require(fixture.launcher.handles.last)
        fake.configure(exitOnStop: true)
        await fixture.store.stop(id)
        try await waitForStatus(fixture, id, .stopped)
    }

    @Test("delete removes both files and publishes removed")
    func deleteRemovesFiles() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: "Gone")
        try await stopSession(fixture, id)

        try await fixture.store.delete(id)

        #expect(!FileManager.default.fileExists(atPath: fixture.directory.metadataURL(for: id).path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.logURL(for: id).path(percentEncoded: false)))
        try await fixture.updates.waitUntil { updates in
            updates.contains { update in
                if case .removed(let removed) = update { return removed == id }
                return false
            }
        }
        await #expect(throws: SessionStoreError.unknownSession(id)) {
            _ = try await fixture.store.transcript(id)
        }
    }

    @Test("delete while live throws busy")
    func deleteWhileLiveIsBusy() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)

        await #expect(throws: SessionStoreError.busy(id)) {
            try await fixture.store.delete(id)
        }
        #expect(FileManager.default.fileExists(atPath: fixture.directory.metadataURL(for: id).path(percentEncoded: false)))
    }

    @Test("delete while launching throws busy")
    func deleteWhileLaunchingIsBusy() async throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let launcher = GatedLauncher()
        let store = SessionStore(directory: directory, launcher: launcher, redactor: CredentialRedactor(environment: [:]))
        let updates = StreamCollector<SessionUpdate>(store.updates())
        defer { updates.cancel() }
        let project = Project(directory: root)

        let creating = Task { try await store.create(project: project, name: nil) }
        try await updates.waitUntil { collected in
            collected.contains { update in
                if case .snapshot(let snapshot) = update { snapshot.hasLiveProcess } else { false }
            }
        }
        let id = try #require(updates.snapshot.lazy.compactMap { update -> SessionID? in
            if case .snapshot(let snapshot) = update { snapshot.id } else { nil }
        }.first)

        await #expect(throws: SessionStoreError.busy(id)) {
            try await store.delete(id)
        }
        launcher.release()
        _ = try await creating.value
        #expect(FileManager.default.fileExists(atPath: directory.metadataURL(for: id).path(percentEncoded: false)))
    }

    @Test("delete waits for the pipeline to end")
    func deleteWaitsForPipeline() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        // The process is gone, but its event stream is still open: the pipeline is still draining.
        fake.emit(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: nil)))
        try await waitForStatus(fixture, id, .stopped)

        let deleting = Task { try await fixture.store.delete(id) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(FileManager.default.fileExists(atPath: fixture.directory.metadataURL(for: id).path(percentEncoded: false)))

        fake.finish()
        try await deleting.value
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.metadataURL(for: id).path(percentEncoded: false)))
    }

    @Test("delete throws busy when the pipeline does not end within the timeout")
    func deleteTimesOutOnPipelineThatDoesNotEnd() async throws {
        let fixture = try makeFixture(deleteWaitTimeout: .milliseconds(100))
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        // Ends the stream at the end of the test, so that no pipeline outlives it.
        defer { fake.finish() }
        // The process is gone, but its event stream never ends: the pipeline does not finish.
        fake.emit(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: nil)))
        try await waitForStatus(fixture, id, .stopped)

        await #expect(throws: SessionStoreError.busy(id)) {
            try await fixture.store.delete(id)
        }
        #expect(FileManager.default.fileExists(atPath: fixture.directory.metadataURL(for: id).path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: fixture.directory.logURL(for: id).path(percentEncoded: false)))
        _ = try await fixture.store.transcript(id)
    }

    @Test("a deleted id does not come back on restore")
    func deletedIdDoesNotReturn() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        try await stopSession(fixture, id)
        try await fixture.store.delete(id)

        let later = SessionStore(
            directory: fixture.directory, launcher: fixture.launcher, redactor: CredentialRedactor(environment: [:])
        )
        #expect(try await later.restore().isEmpty)
    }

    @Test("delete of an unknown id throws unknownSession")
    func deleteUnknownThrows() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = SessionID()

        await #expect(throws: SessionStoreError.unknownSession(id)) {
            try await fixture.store.delete(id)
        }
    }

    @Test("a failed metadata unlink keeps the session, and a later resume appends to its log")
    func failedDeleteKeepsSession() async throws {
        let fixture = try makeFixture()
        let sessions = fixture.directory.sessionsURL.path(percentEncoded: false)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessions)
            StorageTestSupport.remove(fixture.root)
        }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        try await stopSession(fixture, id)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sessions)

        await #expect(throws: SessionStoreError.self) {
            try await fixture.store.delete(id)
        }
        _ = try await fixture.store.transcript(id)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessions)

        try await fixture.store.resume(id)
        let second = try #require(fixture.launcher.handles.last)
        second.emit(.assistantText(AssistantText(text: "back")))
        try await fixture.updates.waitUntil { self.records($0, of: id).contains { if case .assistantText = $0.record.event { true } else { false } } }
        let contents = try SessionLogReader.read(url: fixture.directory.logURL(for: id))
        #expect(contents.records.contains { if case .assistantText = $0.event { true } else { false } })
    }


    /// A fixture whose logs stop at `limit` bytes (S6). The store gets the same limit for its restore check.
    private func makeLimitedFixture(limit: Int) throws -> Fixture {
        let root = try StorageTestSupport.makeScratchFolder()
        let directory = try SessionDirectory.open(root: root)
        let launcher = FakeLauncher()
        let store = SessionStore(
            directory: directory,
            launcher: launcher,
            redactor: CredentialRedactor(environment: [:]),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            openLog: { url throws(StorageError) in try SessionLogWriter(url: url, limit: limit, rawWrite: SessionLogWriter.systemWrite) },
            logLimit: limit
        )
        return Fixture(
            root: root, directory: directory, launcher: launcher, store: store,
            updates: StreamCollector(store.updates()), project: Project(directory: root)
        )
    }

    /// Emits 20 texts of about 210 bytes each into a 1 KiB log: the first refused record starts the limit notice.
    /// Published: 20 records and one limit marker, 21 in all.
    private func fillLimitedLog(_ fixture: Fixture, _ id: SessionID) async throws {
        let fake = try #require(fixture.launcher.handles.first)
        for index in 0..<20 {
            fake.emit(.assistantText(AssistantText(text: "text \(index) " + String(repeating: "x", count: 200))))
        }
        try await fixture.updates.waitUntil { self.records($0, of: id).count == 21 }
    }

    private func isLimitMarker(_ event: AgentEvent) -> Bool {
        if case .hostNotice(let error) = event {
            return error.code == HostNoticeCode.logLimitReached.rawValue
        }
        return false
    }

    @Test("after the limit records are still published with increasing sequences")
    func sequencesContinueAfterLimit() async throws {
        let fixture = try makeLimitedFixture(limit: 1024)
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)

        try await fillLimitedLog(fixture, id)

        #expect(records(fixture.updates.snapshot, of: id).map(\.sequence) == Array(1...21))
    }

    @Test("the limit marker is logged once")
    func limitMarkerLoggedOnce() async throws {
        let fixture = try makeLimitedFixture(limit: 1024)
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)

        try await fillLimitedLog(fixture, id)

        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: id)).records
        #expect(logged.filter { isLimitMarker($0.event) }.count == 1)
        #expect(logged.last.map { isLimitMarker($0.event) } == true)
        #expect(logged.count < 20)
    }

    @Test("snapshot logFull is true after the limit and after restore")
    func logFullAfterLimitAndRestore() async throws {
        let fixture = try makeLimitedFixture(limit: 1024)
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        try await fillLimitedLog(fixture, id)

        let latest = try #require(latestSnapshot(fixture.updates.snapshot, of: id))
        #expect(latest.logFull)

        let later = SessionStore(
            directory: fixture.directory,
            launcher: fixture.launcher,
            redactor: CredentialRedactor(environment: [:]),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            openLog: { url throws(StorageError) in try SessionLogWriter(url: url, limit: 1024, rawWrite: SessionLogWriter.systemWrite) },
            logLimit: 1024
        )
        let restored = try await later.restore()
        #expect(restored.first { $0.id == id }?.logFull == true)
    }

    @Test("mixed sizes: records after a refused large one are published but not logged")
    func mixedSizesAfterLimit() async throws {
        let fixture = try makeLimitedFixture(limit: 1024)
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        let texts = ["small 0", "small 1", "small 2", String(repeating: "L", count: 900), "small 3", "small 4", "small 5"]
        for text in texts {
            fake.emit(.assistantText(AssistantText(text: text)))
        }
        try await fixture.updates.waitUntil { self.records($0, of: id).count == texts.count + 1 }

        #expect(records(fixture.updates.snapshot, of: id).map(\.sequence) == Array(1...(texts.count + 1)))
        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: id)).records
        #expect(logged.filter { isLimitMarker($0.event) }.count == 1)
        #expect(logged.last.map { isLimitMarker($0.event) } == true)
        let loggedTexts = logged.compactMap { record -> String? in
            if case .assistantText(let assistant) = record.event {
                return assistant.text
            }
            return nil
        }
        #expect(loggedTexts == Array(texts.prefix(3)))
    }

    @Test("a log that ends with the limit marker is full after restore, even far below the limit")
    func markerTailIsFullAfterRestore() async throws {
        let fixture = try makeLimitedFixture(limit: 1024)
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        try await fillLimitedLog(fixture, id)
        let logURL = fixture.directory.logURL(for: id)
        let sizeAfterMarker = try Data(contentsOf: logURL).count
        // The restart uses a much larger limit, so only the marker at the end can make the log full.
        let limit = 100_000
        try #require(sizeAfterMarker < limit / 10)

        let later = SessionStore(
            directory: fixture.directory,
            launcher: fixture.launcher,
            redactor: CredentialRedactor(environment: [:]),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            openLog: { url throws(StorageError) in try SessionLogWriter(url: url, limit: limit, rawWrite: SessionLogWriter.systemWrite) },
            logLimit: limit
        )
        let laterUpdates = StreamCollector(later.updates())
        let restored = try await later.restore()
        #expect(restored.first { $0.id == id }?.logFull == true)

        // The refused record is still published, but neither it nor a second marker is written to the log.
        try await later.send("after restart", to: id)
        let fake = try #require(fixture.launcher.handles.last)
        fake.emit(.assistantText(AssistantText(text: "after restart")))
        try await laterUpdates.waitUntil { updates in
            updates.contains { update in
                if case .record(_, _, let record) = update, case .assistantText = record.event {
                    return true
                }
                return false
            }
        }

        #expect(try Data(contentsOf: logURL).count == sizeAfterMarker)
        let logged = try SessionLogReader.read(url: logURL).records
        #expect(logged.filter { isLimitMarker($0.event) }.count == 1)
        #expect(logged.last.map { isLimitMarker($0.event) } == true)
    }

    @Test("a restart with the log one byte under the limit, behind the marker, is full")
    func markerBehindJustUnderLimitIsFull() async throws {
        let fixture = try makeLimitedFixture(limit: 1024)
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        try await fillLimitedLog(fixture, id)
        let sizeAfterMarker = try Data(contentsOf: fixture.directory.logURL(for: id)).count
        // The size check alone says not full here: only the marker at the end of the log can make it full.
        let limit = sizeAfterMarker + 1

        let later = SessionStore(
            directory: fixture.directory,
            launcher: fixture.launcher,
            redactor: CredentialRedactor(environment: [:]),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            openLog: { url throws(StorageError) in try SessionLogWriter(url: url, limit: limit, rawWrite: SessionLogWriter.systemWrite) },
            logLimit: limit
        )
        let restored = try await later.restore()

        #expect(restored.first { $0.id == id }?.logFull == true)
    }

    @Test("transcript after the limit returns the current sequence and the feed applies only newer records")
    func transcriptAfterLimitIsCurrent() async throws {
        let fixture = try makeLimitedFixture(limit: 1024)
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        try await fillLimitedLog(fixture, id)

        let loaded = try await fixture.store.transcript(id)
        #expect(loaded.sequence == 21)
        #expect(loaded.contents.records.contains { isLimitMarker($0.event) })

        var feed = TranscriptFeed()
        _ = feed.beginLoad()
        feed.finishLoad(loaded.contents.records, sequence: loaded.sequence)
        feed.receive(AgentEventRecord(timestamp: Date(timeIntervalSince1970: 1_796_379_400), event: .assistantText(AssistantText(text: "stale"))), sequence: 21)
        #expect(feed.loadedSequence == 21)
        feed.receive(AgentEventRecord(timestamp: Date(timeIntervalSince1970: 1_796_379_401), event: .assistantText(AssistantText(text: "fresh"))), sequence: 22)
        #expect(feed.loadedSequence == 22)
    }

    @Test("create stores the model and launches with it")
    func createStoresModel() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }

        let id = try await fixture.store.create(project: fixture.project, name: nil, model: .sonnet)

        #expect(try MetadataFile.read(id, in: fixture.directory).model == "sonnet")
        #expect(fixture.launcher.requests.last?.model == .sonnet)
    }

    @Test("resume launches with the stored model")
    func resumeUsesStoredModel() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil, model: .haiku)
        let first = try #require(fixture.launcher.handles.first)
        first.emit(.sessionInfo(SessionInfo(sessionId: "cli-1")))
        first.emit(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: nil)))
        try await waitForStatus(fixture, id, .stopped)

        try await fixture.store.resume(id)

        #expect(fixture.launcher.requests.last == LaunchRequest(project: fixture.project, resumeCliSessionId: "cli-1", model: .haiku))
    }

    @Test("an unknown stored model launches without --model and publishes unknownModel once, unlogged")
    func unknownModelLaunchesWithoutModel() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let metadata = SessionMetadata(
            project: fixture.project, agentKind: .claude, cliSessionId: "cli-1", model: "future-model",
            status: .stopped, createdAt: Date(timeIntervalSince1970: 1_796_379_330)
        )
        try MetadataFile.write(metadata, in: fixture.directory)
        _ = try await fixture.store.restore()

        try await fixture.store.resume(metadata.id)
        let first = try #require(fixture.launcher.handles.last)
        first.emit(.processExited(ProcessExit(termination: .exited(code: 0), stopRequested: true, stopStage: nil)))
        try await waitForStatus(fixture, metadata.id, .stopped)
        try await fixture.store.resume(metadata.id)

        #expect(fixture.launcher.requests.count == 2)
        #expect(fixture.launcher.requests.allSatisfy { $0.model == nil })
        let warnings = records(fixture.updates.snapshot, of: metadata.id).filter { record in
            if case .hostNotice(let error) = record.record.event { error.code == HostNoticeCode.unknownModel.rawValue } else { false }
        }
        #expect(warnings.count == 1)
        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: metadata.id)).records
        #expect(!logged.contains { if case .hostNotice = $0.event { true } else { false } })
    }

    // MARK: - S7 auto rules (D15)

    /// A store with a rule book on a new scratch folder. The rules are written before the book loads them. The
    /// blocklist is confirmed unless `confirmed` is false. The project of the store is the scratch folder.
    private func makeAutoFixture(confirmed: Bool = true, autoAllowTimeout: Duration = .seconds(5),
                                 rules: (Project) -> [AutoRule]) throws -> Fixture {
        let root = try StorageTestSupport.makeScratchFolder()
        let project = Project(directory: root)
        try RuleFile.saveRules(rules(project), in: root)
        if confirmed {
            try RuleFile.confirmBlocklist(in: root, at: Date(timeIntervalSince1970: 1_796_379_330))
        }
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
            autoAllowTimeout: autoAllowTimeout
        )
        return Fixture(
            root: root, directory: directory, launcher: launcher, store: store,
            updates: StreamCollector(store.updates()), project: project
        )
    }

    private func autoRule(_ id: String, _ tool: String, _ pattern: String, _ project: Project) -> AutoRule {
        AutoRule(id: id, toolName: tool, pattern: pattern, scope: .project(project),
                 createdAt: Date(timeIntervalSince1970: 1_796_379_000))
    }

    private func bashRequest(_ id: String, _ command: String) -> AgentEvent {
        .permissionRequest(PermissionRequest(id: id, toolName: "Bash", toolCallId: "t-\(id)", input: ["command": .string(command)]))
    }

    /// The snapshots of one session, in order.
    private func snapshots(_ updates: [SessionUpdate], of id: SessionID) -> [SessionSnapshot] {
        updates.compactMap { update in
            if case .snapshot(let snapshot) = update, snapshot.metadata.id == id { return snapshot }
            return nil
        }
    }

    /// The number of `host.autoRuleFailed` notices of one session. They are published, not logged.
    private func autoRuleFailures(_ updates: [SessionUpdate], of id: SessionID) -> Int {
        records(updates, of: id).filter { entry in
            if case .hostNotice(let error) = entry.record.event {
                return error.code == HostNoticeCode.autoRuleFailed.rawValue
            }
            return false
        }.count
    }

    @Test("a matching rule auto-allows and no snapshot shows needsYou(permission)")
    func matchingRuleAutoAllows() async throws {
        let fixture = try makeAutoFixture { [autoRule("r1", "Bash", "git status", $0)] }
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        fake.emit(bashRequest("p1", "git status"))
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { entry in
                if case .requestResolved = entry.record.event { return true }
                return false
            }
        }

        let all = fixture.updates.snapshot
        #expect(!snapshots(all, of: id).contains { $0.status == .needsYou(.permission) })
        #expect(!snapshots(all, of: id).contains { $0.pendingRequests.contains { $0.id == "p1" } })
        #expect(fake.autoAllows == [FakeAgentSession.AutoAllow(requestId: "p1", ruleId: "r1")])
        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: id)).records
        let resolutions = logged.compactMap { record -> RequestResolution? in
            if case .requestResolved(let resolution) = record.event { return resolution }
            return nil
        }
        #expect(resolutions.map(\.decidedBy) == [.autoRule])
        #expect(resolutions.first?.ruleSummary == RuleSummary(toolName: "Bash", pattern: "git status", scope: .project))
        #expect(try MetadataFile.read(id, in: fixture.directory).status != .needsYou(.permission))
    }

    @Test("switching the rules off while the store runs keeps a matching request pending")
    func switchingRulesOffAtRuntimeStopsAutoAllow() async throws {
        // Same instance as the app uses: the switch is set on the rule book the store already holds.
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let project = Project(directory: root)
        let book = RuleBook(root: root)
        try book.add(autoRule("r1", "Bash", "git status", project))
        try book.confirmBlocklist(at: Date(timeIntervalSince1970: 1_796_379_330))
        let directory = try SessionDirectory.open(root: root)
        let launcher = FakeLauncher()
        let store = SessionStore(
            directory: directory,
            launcher: launcher,
            redactor: CredentialRedactor(environment: [:]),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            rules: book
        )
        let updates = StreamCollector(store.updates())
        let id = try await store.create(project: project, name: nil)
        let fake = try #require(launcher.handles.first)

        try book.setEnabled(false)
        fake.emit(bashRequest("p1", "git status"))
        try await updates.waitUntil { updates in
            snapshots(updates, of: id).contains { $0.status == .needsYou(.permission) }
        }
        #expect(fake.autoAllows.isEmpty)
        #expect(snapshots(updates.snapshot, of: id).last?.pendingRequests.map(\.id) == ["p1"])
    }

    @Test("a blocklisted request stays pending")
    func blocklistedRequestStaysPending() async throws {
        let fixture = try makeAutoFixture { [autoRule("r1", "Bash", "rm x", $0)] }
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        fake.emit(bashRequest("p1", "rm x"))
        try await fixture.updates.waitUntil { updates in
            snapshots(updates, of: id).contains { $0.status == .needsYou(.permission) }
        }
        #expect(fake.autoAllows.isEmpty)
        #expect(snapshots(fixture.updates.snapshot, of: id).last?.pendingRequests.map(\.id) == ["p1"])
    }

    @Test("a failed autoAllow returns the request to the user with autoRuleFailed")
    func failedAutoAllowReturnsToUser() async throws {
        let fixture = try makeAutoFixture { [autoRule("r1", "Bash", "git status", $0)] }
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.configure(autoAllowError: FakeLauncher.LaunchFailureForTest())

        fake.emit(bashRequest("p1", "git status"))
        try await fixture.updates.waitUntil { autoRuleFailures($0, of: id) == 1 }

        let last = try #require(snapshots(fixture.updates.snapshot, of: id).last)
        #expect(last.status == .needsYou(.permission))
        #expect(last.pendingRequests.map(\.id) == ["p1"])
        #expect(fake.autoAllows.count == 1)
        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: id)).records
        #expect(!logged.contains { if case .hostNotice = $0.event { true } else { false } })
        #expect(try MetadataFile.read(id, in: fixture.directory).status == .needsYou(.permission))
    }

    @Test("a hanging autoAllow returns the request to the user")
    func hangingAutoAllowReturnsToUser() async throws {
        let fixture = try makeAutoFixture(autoAllowTimeout: .milliseconds(50)) { [autoRule("r1", "Bash", "git status", $0)] }
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.configure(autoAllowHangs: true)

        fake.emit(bashRequest("p1", "git status"))
        try await fixture.updates.waitUntil { autoRuleFailures($0, of: id) == 1 }

        let last = try #require(snapshots(fixture.updates.snapshot, of: id).last)
        #expect(last.status == .needsYou(.permission))
        #expect(last.pendingRequests.map(\.id) == ["p1"])
    }

    @Test("a hanging autoAllow cancelled by the timeout is never written later")
    func cancelledAutoAllowIsNeverWrittenLater() async throws {
        let fixture = try makeAutoFixture(autoAllowTimeout: .milliseconds(50)) { [autoRule("r1", "Bash", "git status", $0)] }
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.configure(autoAllowHangs: true)

        fake.emit(bashRequest("p1", "git status"))
        try await fixture.updates.waitUntil { autoRuleFailures($0, of: id) == 1 }
        try await waitUntilCancelled(fake, count: 1)

        #expect(fake.autoAllows.isEmpty)
        #expect(!records(fixture.updates.snapshot, of: id).contains { entry in
            if case .requestResolved = entry.record.event { return true }
            return false
        })
    }

    @Test("an auto-allow that completes after the timeout is recorded once, and a later answer is refused")
    func lateAutoAllowIsRecordedOnce() async throws {
        let fixture = try makeAutoFixture(autoAllowTimeout: .milliseconds(50)) { [autoRule("r1", "Bash", "git status", $0)] }
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.configure(autoAllowHeld: true)

        fake.emit(bashRequest("p1", "git status"))
        try await waitUntilCancelled(fake, count: 1)
        // The write is already on its way: the timeout must not hand the request back to the user.
        fake.releaseHeldAutoAllow()
        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { entry in
                if case .requestResolved = entry.record.event { return true }
                return false
            }
        }

        let all = fixture.updates.snapshot
        #expect(autoRuleFailures(all, of: id) == 0)
        #expect(!snapshots(all, of: id).contains { $0.status == .needsYou(.permission) })
        let logged = try SessionLogReader.read(url: fixture.directory.logURL(for: id)).records
        let resolutions = logged.compactMap { record -> RequestResolution? in
            if case .requestResolved(let resolution) = record.event { return resolution }
            return nil
        }
        #expect(resolutions.map(\.decidedBy) == [.autoRule])
        #expect(fake.autoAllows == [FakeAgentSession.AutoAllow(requestId: "p1", ruleId: "r1")])
        await #expect(throws: SessionStoreError.agent("The request is no longer pending.")) {
            try await fixture.store.respond(to: "p1", in: id, with: .deny(message: "no"))
        }
    }

    /// Polls until the fake saw `count` cancelled auto-allow calls. Bounded, so a missing cancellation fails the test.
    private func waitUntilCancelled(_ fake: FakeAgentSession, count: Int) async throws {
        for _ in 0..<400 where fake.autoAllowCancellations < count {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(fake.autoAllowCancellations >= count)
    }

    @Test("no rule applies without a confirmed blocklist")
    func noRuleWithoutConfirmedBlocklist() async throws {
        let fixture = try makeAutoFixture(confirmed: false) { [autoRule("r1", "Bash", "git status", $0)] }
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)

        fake.emit(bashRequest("p1", "git status"))
        try await fixture.updates.waitUntil { updates in
            snapshots(updates, of: id).contains { $0.status == .needsYou(.permission) }
        }
        #expect(fake.autoAllows.isEmpty)
    }

    // MARK: - Project instructions (S8, D16)

    /// A store whose resume recomposes the instructions with `digest`; `instructionsDigest` of the session is `digest-a`.
    private func makeInstructionsFixture(recomposedDigest: String) throws -> Fixture {
        let root = try StorageTestSupport.makeScratchFolder()
        let directory = try SessionDirectory.open(root: root)
        let launcher = FakeLauncher()
        let store = SessionStore(
            directory: directory,
            launcher: launcher,
            redactor: CredentialRedactor(environment: [:]),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            instructionsSource: { _ in SessionInstructions(text: "Neu.", digest: recomposedDigest) }
        )
        return Fixture(
            root: root, directory: directory, launcher: launcher, store: store,
            updates: StreamCollector(store.updates()), project: Project(directory: root)
        )
    }

    private func promptPath(_ fixture: Fixture, _ id: SessionID) -> String {
        fixture.directory.promptFileURL(for: id).path(percentEncoded: false)
    }

    @Test("create writes a 0600 prompt file and passes its path")
    func createWritesPromptFile() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let instructions = SessionInstructions(text: "Antworte knapp.", digest: "digest-a")
        let id = try await fixture.store.create(project: fixture.project, name: nil, instructions: instructions)
        let path = promptPath(fixture, id)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "Antworte knapp.")
        #expect(try StorageTestSupport.permissions(of: path) == 0o600)
        #expect(fixture.launcher.requests.last?.appendSystemPromptFile == path)
    }

    @Test("resume passes the same file")
    func resumePassesSameFile() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let instructions = SessionInstructions(text: "Antworte knapp.", digest: "digest-a")
        let id = try await fixture.store.create(project: fixture.project, name: nil, instructions: instructions)
        try await stopSession(fixture, id)
        try await fixture.store.resume(id)
        #expect(fixture.launcher.requests.last?.appendSystemPromptFile == promptPath(fixture, id))
    }

    @Test("a recomposed file with another digest is not passed without trust")
    func recomposedFileWithOtherDigestIsNotPassed() async throws {
        let fixture = try makeInstructionsFixture(recomposedDigest: "digest-b")
        defer { StorageTestSupport.remove(fixture.root) }
        let instructions = SessionInstructions(text: "Antworte knapp.", digest: "digest-a")
        let id = try await fixture.store.create(project: fixture.project, name: nil, instructions: instructions)
        let path = promptPath(fixture, id)
        // The file is gone (for example after a restore on another machine): it must be recomposed and trusted again.
        try FileManager.default.removeItem(atPath: path)
        try await stopSession(fixture, id)
        try await fixture.store.resume(id)
        #expect(fixture.launcher.requests.last?.appendSystemPromptFile == nil)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("resume with another digest publishes instructionsNotApplied and launches without the file")
    func resumeWithOtherDigestPublishesNotice() async throws {
        let fixture = try makeInstructionsFixture(recomposedDigest: "digest-b")
        defer { StorageTestSupport.remove(fixture.root) }
        let instructions = SessionInstructions(text: "Antworte knapp.", digest: "digest-a")
        let id = try await fixture.store.create(project: fixture.project, name: nil, instructions: instructions)
        try FileManager.default.removeItem(atPath: promptPath(fixture, id))
        try await stopSession(fixture, id)
        try await fixture.store.resume(id)
        #expect(fixture.launcher.requests.last?.appendSystemPromptFile == nil)
        try await fixture.updates.waitUntil { updates in
            self.records(updates, of: id).contains { record in
                if case .hostNotice(let notice) = record.record.event { return notice.code == HostNoticeCode.instructionsNotApplied.rawValue }
                return false
            }
        }
    }

    @Test("resume with the same digest writes the recomposed file again and passes it")
    func resumeWithSameDigestRewritesFile() async throws {
        let fixture = try makeInstructionsFixture(recomposedDigest: "digest-a")
        defer { StorageTestSupport.remove(fixture.root) }
        let instructions = SessionInstructions(text: "Antworte knapp.", digest: "digest-a")
        let id = try await fixture.store.create(project: fixture.project, name: nil, instructions: instructions)
        let path = promptPath(fixture, id)
        try FileManager.default.removeItem(atPath: path)
        try await stopSession(fixture, id)
        try await fixture.store.resume(id)
        #expect(fixture.launcher.requests.last?.appendSystemPromptFile == path)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "Neu.")
        #expect(try StorageTestSupport.permissions(of: path) == 0o600)
    }

    @Test("send with a skill logs the skill use")
    func sendWithSkillLogsSkillUse() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let use = SkillUse(name: "review", arguments: "a.swift")
        func skillOf(_ event: AgentEvent) -> SkillUse? {
            if case .userMessage(let message) = event { return message.skill }
            return nil
        }
        try await fixture.store.send("Prüfe a.swift.", skill: use, to: id)
        let fake = try #require(fixture.launcher.handles.last)
        #expect(fake.skills == [use])
        try await fixture.updates.waitUntil { updates in
            self.records(updates, of: id).contains { skillOf($0.record.event) == use }
        }
        let transcript = try await fixture.store.transcript(id)
        #expect(transcript.contents.records.compactMap { skillOf($0.event) } == [use])
    }

    @Test("delete removes the prompt file")
    func deleteRemovesPromptFile() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let instructions = SessionInstructions(text: "Antworte knapp.", digest: "digest-a")
        let id = try await fixture.store.create(project: fixture.project, name: nil, instructions: instructions)
        let path = promptPath(fixture, id)
        try await stopSession(fixture, id)
        try await fixture.store.delete(id)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    // MARK: - Model switch (S8)

    /// A store whose model switch gives up after `modelSwitchTimeout`.
    private func makeSwitchFixture(modelSwitchTimeout: Duration = .seconds(10)) throws -> Fixture {
        let root = try StorageTestSupport.makeScratchFolder()
        let directory = try SessionDirectory.open(root: root)
        let launcher = FakeLauncher()
        let store = SessionStore(
            directory: directory,
            launcher: launcher,
            redactor: CredentialRedactor(environment: [:]),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            modelSwitchTimeout: modelSwitchTimeout
        )
        return Fixture(
            root: root, directory: directory, launcher: launcher, store: store,
            updates: StreamCollector(store.updates()), project: Project(directory: root)
        )
    }

    @Test("switch while busy is refused")
    func switchWhileBusyIsRefused() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil, model: .haiku)
        let fake = try #require(fixture.launcher.handles.last)
        fake.emit(.assistantText(AssistantText(text: "working")))
        try await waitForStatus(fixture, id, .running)
        await #expect(throws: SessionStoreError.busy(id)) {
            try await fixture.store.switchModel(id, to: .sonnet)
        }
        #expect(fake.modelSwitches.isEmpty)
    }

    @Test("a timeout keeps the model and gives modelSwitchFailed")
    func timeoutKeepsModelAndNotifies() async throws {
        let fixture = try makeSwitchFixture(modelSwitchTimeout: .milliseconds(100))
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil, model: .haiku)
        let fake = try #require(fixture.launcher.handles.last)
        fake.configureModelSwitch(.hangs)
        try await fixture.store.switchModel(id, to: .sonnet)
        let metadata = try MetadataFile.read(id, in: fixture.directory)
        #expect(metadata.model == "haiku")
        try await fixture.updates.waitUntil { updates in
            self.records(updates, of: id).contains { record in
                if case .hostNotice(let notice) = record.record.event { return notice.code == HostNoticeCode.modelSwitchFailed.rawValue }
                return false
            }
        }
    }

    @Test("a stopped session only updates metadata")
    func stoppedSessionOnlyUpdatesMetadata() async throws {
        let fixture = try makeSwitchFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil, model: .haiku)
        try await stopSession(fixture, id)
        let launches = fixture.launcher.requests.count
        try await fixture.store.switchModel(id, to: .sonnet)
        #expect(try MetadataFile.read(id, in: fixture.directory).model == "sonnet")
        #expect(fixture.launcher.requests.count == launches)
    }

    @Test("a switch publishes modelChanged and stores the new model")
    func switchPublishesModelChanged() async throws {
        let fixture = try makeSwitchFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil, model: .haiku)
        let fake = try #require(fixture.launcher.handles.last)
        fake.configureModelSwitch(.reports("claude-sonnet-5-5"))
        try await fixture.store.switchModel(id, to: .sonnet)
        #expect(fake.modelSwitches == [.sonnet])
        #expect(try MetadataFile.read(id, in: fixture.directory).model == "sonnet")
        try await fixture.updates.waitUntil { updates in
            self.records(updates, of: id).contains { $0.record.event == .modelChanged(ModelChange(from: "haiku", to: "sonnet")) }
        }
    }

    // MARK: - Usage (S8)

    @Test("the newest rate limit across sessions is published as usage")
    func newestRateLimitIsPublishedAsUsage() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let first = try await fixture.store.create(project: fixture.project, name: "A")
        let second = try await fixture.store.create(project: fixture.project, name: "B")
        let fakeA = try #require(fixture.launcher.handles.first)
        let fakeB = try #require(fixture.launcher.handles.last)

        fakeA.emit(.rateLimit(RateLimitStatus(status: "allowed", limitType: "five_hour")))
        fakeB.emit(.rateLimit(RateLimitStatus(status: "warning", limitType: "seven_day")))
        try await fixture.updates.waitUntil { updates in
            updates.contains { if case .usage(let usage) = $0 { return usage.status.status == "warning" } else { return false } }
        }
        let latest = fixture.updates.snapshot.compactMap { update -> UsageState? in
            if case .usage(let usage) = update { return usage } else { return nil }
        }.last
        #expect(latest?.sessionId == second)
        #expect(latest?.status.limitType == "seven_day")
        _ = first
    }

    // MARK: - Rule evaluation off the actor (B3)

    /// A store whose rule book (data root) and project are side by side, with an injected path resolver and time limit.
    private func makeSlowRuleFixture(resolver: any RulePathResolver, timeout: Duration) throws -> Fixture {
        let base = try StorageTestSupport.makeScratchFolder()
        let dataRoot = base.appending(path: "data", directoryHint: .isDirectory)
        let folder = base.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let project = Project(directory: folder)
        try RuleFile.saveRules([autoRule("r1", "Read", "src/**", project)], in: dataRoot)
        try RuleFile.confirmBlocklist(in: dataRoot, at: Date(timeIntervalSince1970: 1_796_379_330))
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
            rules: RuleBook(root: dataRoot),
            autoAllowTimeout: .seconds(5),
            pathResolver: resolver,
            ruleEvaluationTimeout: timeout
        )
        return Fixture(
            root: base, directory: directory, launcher: launcher, store: store,
            updates: StreamCollector(store.updates()), project: project
        )
    }

    private func readRequest(_ project: Project, id: String) -> AgentEvent {
        .permissionRequest(PermissionRequest(id: id, toolName: "Read", toolCallId: "t-\(id)",
                                             input: ["file_path": .string(project.path + "/src/a.swift")]))
    }

    @Test("a hanging path resolver does not block the store")
    func aHangingPathResolverDoesNotBlockTheStore() async throws {
        let resolver = BlockingPathResolver(answer: "src/a.swift")
        let fixture = try makeSlowRuleFixture(resolver: resolver, timeout: .seconds(10))
        defer {
            resolver.release()
            StorageTestSupport.remove(fixture.root)
        }
        _ = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(readRequest(fixture.project, id: "p1"))
        for _ in 0..<2000 where resolver.callCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(resolver.callCount == 1)

        // The store answers while the resolver still hangs. A blocked store would hang this await, and the suite's
        // time limit reports it. No wall-clock bound: it flaked on a loaded runner.
        _ = await fixture.store.snapshots()
    }

    @Test("a rule evaluation that times out asks the user with a notice")
    func aRuleEvaluationTimeoutAsksTheUserWithANotice() async throws {
        let resolver = BlockingPathResolver(answer: "src/a.swift")
        let fixture = try makeSlowRuleFixture(resolver: resolver, timeout: .milliseconds(50))
        defer {
            resolver.release()
            StorageTestSupport.remove(fixture.root)
        }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(readRequest(fixture.project, id: "p1"))

        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { entry in
                if case .hostNotice(let error) = entry.record.event {
                    return error.code == HostNoticeCode.ruleEvaluationTimedOut.rawValue
                }
                return false
            }
        }
        try await waitForStatus(fixture, id, .needsYou(.permission))
        #expect(fake.autoAllows.isEmpty)
    }

    @Test("a slow evaluation keeps the event order and still allows")
    func aSlowEvaluationKeepsTheEventOrderAndStillAllows() async throws {
        let resolver = BlockingPathResolver(answer: "src/a.swift")
        let fixture = try makeSlowRuleFixture(resolver: resolver, timeout: .seconds(10))
        defer {
            resolver.release()
            StorageTestSupport.remove(fixture.root)
        }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(readRequest(fixture.project, id: "p1"))
        fake.emit(.assistantText(AssistantText(text: "after")))
        for _ in 0..<2000 where resolver.callCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        resolver.release()

        try await fixture.updates.waitUntil { updates in
            records(updates, of: id).contains { $0.record.event.kind == "requestResolved" }
        }
        let kinds = records(fixture.updates.snapshot, of: id).map { $0.record.event.kind }
        let requestIndex = try #require(kinds.firstIndex(of: "permissionRequest"))
        let textIndex = try #require(kinds.firstIndex(of: "assistantText"))
        #expect(requestIndex < textIndex)
        #expect(fake.autoAllows == [FakeAgentSession.AutoAllow(requestId: "p1", ruleId: "r1")])
    }

    @Test("an older window is read before an offset of the log")
    func olderTranscriptReadsBeforeOffset() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.assistantText(AssistantText(text: "first")))
        fake.emit(.assistantText(AssistantText(text: "second")))
        try await fixture.updates.waitUntil { self.records($0, of: id).count >= 2 }

        let url = fixture.directory.logURL(for: id)
        let all = try SessionLogReader.read(url: url).records
        let bytes = try Data(contentsOf: url)
        // The log ends with a newline; the last line starts after the newline before it.
        let lastLineStart = try #require(bytes.dropLast().lastIndex(of: 0x0A)) + 1
        let window = try await fixture.store.olderTranscript(id, before: lastLineStart)

        #expect(window.records == Array(all.dropLast()))
        #expect(window.end == lastLineStart)
    }

    @Test("an older window of an unknown session throws unknownSession")
    func olderTranscriptUnknownSessionThrows() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = SessionID()
        await #expect(throws: SessionStoreError.unknownSession(id)) {
            _ = try await fixture.store.olderTranscript(id, before: 1)
        }
    }

    @Test("the tail size of a chat can be given")
    func transcriptHonoursTailBytes() async throws {
        let fixture = try makeFixture()
        defer { StorageTestSupport.remove(fixture.root) }
        let id = try await fixture.store.create(project: fixture.project, name: nil)
        let fake = try #require(fixture.launcher.handles.first)
        fake.emit(.assistantText(AssistantText(text: "first")))
        fake.emit(.assistantText(AssistantText(text: "second")))
        try await fixture.updates.waitUntil { self.records($0, of: id).count >= 2 }

        let contents = try await fixture.store.transcript(id, tailBytes: 1).contents
        #expect(contents.truncatedHead)
        #expect(contents.records.count <= 1)
    }
}
