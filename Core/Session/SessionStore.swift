import Foundation

/// Error of a `SessionStore` call.
public enum SessionStoreError: Error, Sendable, Hashable {
    case unknownSession(SessionID), notResumable(SessionID), busy(SessionID), notRunning(SessionID)
    case agent(String), storage(StorageError)
    /// Stub marker (O1): thrown by methods that are declared in S5 step T9 and implemented in T11.
    /// Removed once T11 is done.
    case unimplemented
}

/// Owns the sessions of the app: one pipeline per running process, the persisted metadata and logs, and the
/// `SessionUpdate`s for the UI. Every event is redacted, logged, and reduced before it is published.
public actor SessionStore {
    /// Per-session state held by the actor. A class, because the actor mutates it in place.
    private final class Entry {
        var metadata: SessionMetadata
        var state: SessionState
        let log: SessionLogWriter?
        /// The live process, nil when no process runs (stopped, crashed, launch failed).
        var handle: (any AgentSessionHandle)?
        var usedFallbackShell = false
        /// Records published by this store instance (see `SessionUpdate.record`).
        var sequence = 0
        var pipeline: Task<Void, Never>?
        /// Counts the launches of this session. A pipeline clears `handle` only if it is still the current one.
        var generation = 0
        /// True while a launch is awaited, so that two calls cannot start two processes.
        var launching = false

        init(metadata: SessionMetadata, state: SessionState, log: SessionLogWriter?) {
            self.metadata = metadata
            self.state = state
            self.log = log
        }
    }

    private let directory: SessionDirectory
    private let launcher: any AgentLauncher
    private let redactor: CredentialRedactor
    private let clock: @Sendable () -> Date
    private let broadcast = Broadcast<SessionUpdate>()
    private var entries: [SessionID: Entry] = [:]

    public init(directory: SessionDirectory, launcher: any AgentLauncher, redactor: CredentialRedactor,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.launcher = launcher
        self.redactor = redactor
        self.clock = now
    }

    /// A stream of the updates from now on. Subscribe before `restore()` or `create(project:name:)`.
    public nonisolated func updates() -> AsyncStream<SessionUpdate> {
        broadcast.subscribe()
    }

    // MARK: - Commands

    /// Loads the metadata of every session. No process starts. Not implemented before T11.
    public func restore() throws(SessionStoreError) -> [SessionSnapshot] {
        throw .unimplemented
    }

    /// Writes the metadata (status starting, `pendingCliSessionId` a fresh UUID), opens the log, and launches with
    /// `newCliSessionId`. Throws `.storage` if the log or the metadata cannot be written; nothing is launched then.
    /// A launch failure does not throw: the session exists with `needsYou(error)` and a logged `launchFailed`.
    public func create(project: Project, name: String?) async throws(SessionStoreError) -> SessionID {
        let id = SessionID()
        let pending = UUID().uuidString.lowercased()
        let metadata = SessionMetadata(
            id: id,
            name: name.flatMap { $0.isEmpty ? nil : $0 },
            project: project,
            agentKind: .claude,
            pendingCliSessionId: pending,
            status: .starting,
            createdAt: clock()
        )
        let log: SessionLogWriter
        do {
            log = try SessionLogWriter(url: directory.logURL(for: id))
        } catch {
            throw .storage(error)
        }
        do {
            try MetadataFile.write(metadata, in: directory)
        } catch {
            log.close()
            throw .storage(error)
        }
        let entry = Entry(metadata: metadata, state: SessionState(), log: log)
        entries[id] = entry
        broadcast.yield(.snapshot(snapshot(entry)))
        await launch(LaunchRequest(project: project, newCliSessionId: pending), id: id)
        return id
    }

    /// Sends a prompt. With no live process, the session is started first (`--resume` with the CLI id, or
    /// `--session-id` with the pending id if the CLI never reported one). Refused with `busy` unless `canSend`.
    public func send(_ prompt: String, to id: SessionID) async throws(SessionStoreError) {
        let handle = try await liveHandle(for: id)
        try await forward { try await handle.send(prompt: prompt) }
    }

    /// Answers a pending request. A request that is no longer pending gives `agent` with a message; the state
    /// does not change.
    public func respond(to requestId: String, in id: SessionID, with decision: UserDecision) async throws(SessionStoreError) {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        guard let handle = entry.handle else { throw .notRunning(id) }
        try await forward { try await handle.respond(to: requestId, with: decision) }
    }

    /// Interrupts the running turn.
    public func interrupt(_ id: SessionID) async throws(SessionStoreError) {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        guard let handle = entry.handle else { throw .notRunning(id) }
        try await forward { try await handle.interrupt() }
    }

    /// Stops the process of a session. Not implemented before T11.
    public func stop(_ id: SessionID) async {}

    /// Starts a stopped or crashed session again through its CLI id. Refused with `busy` while a process runs.
    public func resume(_ id: SessionID) async throws(SessionStoreError) {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        guard entry.handle == nil else { throw .busy(id) }
        _ = try await startProcess(id)
    }

    /// Clears the turn end, error and crash markers the user has seen (D12). Pending requests stay.
    public func acknowledge(_ id: SessionID) {
        guard let entry = entries[id] else { return }
        entry.state.acknowledge()
        if !persistMetadataIfChanged(entry, movesPendingId: false) {
            publishWarning(.init(message: "Writing the session metadata failed.", code: "host.metadataWriteFailed"), entry)
        }
        broadcast.yield(.snapshot(snapshot(entry)))
    }

    /// Stops every running session in parallel. Not implemented before T11.
    public func stopAll(timeout: Duration) async {}

    /// Stores a new name in the metadata.
    public func rename(_ id: SessionID, to name: String) throws(SessionStoreError) {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        var updated = entry.metadata
        updated.name = name
        do {
            try MetadataFile.write(updated, in: directory)
        } catch {
            throw .storage(error)
        }
        entry.metadata = updated
        broadcast.yield(.snapshot(snapshot(entry)))
    }

    /// The log of a session, read from disk, with the store's current sequence for it.
    public func transcript(_ id: SessionID) throws(SessionStoreError) -> LoadedTranscript {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        do {
            let contents = try SessionLogReader.read(url: directory.logURL(for: id))
            return LoadedTranscript(contents: contents, sequence: entry.sequence)
        } catch {
            throw .storage(error)
        }
    }

    // MARK: - Process start

    /// The live process of a session, started first if it has none.
    private func liveHandle(for id: SessionID) async throws(SessionStoreError) -> any AgentSessionHandle {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        if let handle = entry.handle {
            guard snapshot(entry).canSend else { throw .busy(id) }
            return handle
        }
        return try await startProcess(id)
    }

    /// Starts the process of a session that has none. The CLI id is the one from `sessionInfo` (`--resume`), or the
    /// pending id before the CLI reported one (`--session-id`). A session with neither cannot be started.
    private func startProcess(_ id: SessionID) async throws(SessionStoreError) -> any AgentSessionHandle {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        guard !entry.launching else { throw .busy(id) }
        let cliId = entry.metadata.cliSessionId
        let pendingId = entry.metadata.pendingCliSessionId
        guard cliId != nil || pendingId != nil else { throw .notResumable(id) }
        let request = LaunchRequest(
            project: entry.metadata.project,
            newCliSessionId: cliId == nil ? pendingId : nil,
            resumeCliSessionId: cliId
        )
        await launch(request, id: id)
        guard let handle = entry.handle else {
            throw .agent("Claude could not be started.")
        }
        return handle
    }

    /// Starts the process for a session. A launch failure is logged as `launchFailed`, not thrown.
    private func launch(_ request: LaunchRequest, id: SessionID) async {
        guard let entry = entries[id] else { return }
        entry.launching = true
        defer { entry.launching = false }
        let launched: LaunchedSession
        do {
            launched = try await launcher.launch(request)
        } catch {
            record(.launchFailed(LaunchFailure(message: "Claude could not be started: \(error)")), in: entry)
            return
        }
        entry.generation += 1
        let generation = entry.generation
        entry.handle = launched.handle
        entry.usedFallbackShell = launched.usedFallbackShell
        // Subscribe before start, so that no event of the process is lost.
        let events = launched.handle.subscribe()
        entry.pipeline = Task { [weak self] in
            for await event in events {
                await self?.ingest(event, id: id)
            }
            await self?.pipelineEnded(id: id, generation: generation)
        }
        launched.handle.start()
    }

    // MARK: - Pipeline

    private func ingest(_ event: AgentEvent, id: SessionID) {
        guard let entry = entries[id] else { return }
        record(redactor.redact(event), in: entry)
    }

    private func pipelineEnded(id: SessionID, generation: Int) {
        guard let entry = entries[id], entry.generation == generation else { return }
        entry.handle = nil
        entry.pipeline = nil
    }

    /// One event, in one actor step: log, sequence, reduce, persist metadata if it changed, publish.
    /// A failed log append or metadata write publishes an `agentError` after the record. That error is not logged
    /// and does not change the state, so the session keeps running.
    private func record(_ event: AgentEvent, in entry: Entry) {
        let id = entry.metadata.id
        let stamped = AgentEventRecord(timestamp: clock(), event: event)
        let logged = append(stamped, to: entry)
        entry.sequence += 1
        broadcast.yield(.record(id, sequence: entry.sequence, stamped))
        entry.state.apply(event)
        if case .processExited = event {
            entry.handle = nil
        }
        let movesPendingId: Bool
        if case .sessionInfo(let info) = event {
            movesPendingId = info.sessionId != nil
        } else {
            movesPendingId = false
        }
        let saved = persistMetadataIfChanged(entry, movesPendingId: movesPendingId)
        broadcast.yield(.snapshot(snapshot(entry)))

        if !logged {
            publishWarning(.init(message: "Writing the session log failed.", code: "host.logWriteFailed"), entry)
        }
        if !saved {
            publishWarning(.init(message: "Writing the session metadata failed.", code: "host.metadataWriteFailed"), entry)
        }
    }

    /// Publishes an `agentError` record that is not logged and does not change the state.
    private func publishWarning(_ error: AgentError, _ entry: Entry) {
        entry.sequence += 1
        let warning = AgentEventRecord(timestamp: clock(), event: .agentError(error))
        broadcast.yield(.record(entry.metadata.id, sequence: entry.sequence, warning))
    }

    /// `true` if the record was appended to the log.
    private func append(_ record: AgentEventRecord, to entry: Entry) -> Bool {
        guard let log = entry.log else { return false }
        do {
            try log.append(record)
            return true
        } catch {
            return false
        }
    }

    /// Copies status and CLI ids into the metadata and writes it, if one of them changed. A received `sessionInfo`
    /// moves the pending id into `cliSessionId` (OPEN-2). `true` if nothing changed or the write succeeded.
    private func persistMetadataIfChanged(_ entry: Entry, movesPendingId: Bool) -> Bool {
        var updated = entry.metadata
        updated.update(from: entry.state, at: clock())
        if movesPendingId {
            updated.pendingCliSessionId = nil
        }
        guard updated.status != entry.metadata.status
            || updated.cliSessionId != entry.metadata.cliSessionId
            || updated.pendingCliSessionId != entry.metadata.pendingCliSessionId else {
            return true
        }
        do {
            try MetadataFile.write(updated, in: directory)
            entry.metadata = updated
            return true
        } catch {
            entry.metadata = updated
            return false
        }
    }

    private func snapshot(_ entry: Entry) -> SessionSnapshot {
        SessionSnapshot(
            metadata: entry.metadata,
            status: entry.state.status,
            pendingRequests: entry.state.pendingRequests,
            usedFallbackShell: entry.usedFallbackShell
        )
    }

    /// Runs a call on the live process. Any error becomes `agent` with a message; the session state is unchanged.
    private func forward(_ body: () async throws -> Void) async throws(SessionStoreError) {
        do {
            try await body()
        } catch {
            throw .agent(Self.agentMessage(for: error))
        }
    }

    private static func agentMessage(for error: any Error) -> String {
        if case ClaudeSessionError.requestNotPending = error {
            return "The request is no longer pending."
        }
        return "Claude did not accept the command."
    }
}
