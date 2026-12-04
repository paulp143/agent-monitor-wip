import Foundation

/// Error of a `SessionStore` call.
public enum SessionStoreError: Error, Sendable, Hashable {
    case unknownSession(SessionID), notResumable(SessionID), busy(SessionID), notRunning(SessionID)
    case agent(String), storage(StorageError)
    /// Stub marker (O1): thrown by methods that are declared in S5 step T9 and implemented in T10/T11.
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
        var handle: (any AgentSessionHandle)?
        var usedFallbackShell = false
        /// Records published by this store instance (see `SessionUpdate.record`).
        var sequence = 0
        var pipeline: Task<Void, Never>?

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

    /// Sends a prompt. Not implemented before T10.
    public func send(_ prompt: String, to id: SessionID) async throws(SessionStoreError) {
        throw .unimplemented
    }

    /// Answers a pending request. Not implemented before T10.
    public func respond(to requestId: String, in id: SessionID, with decision: UserDecision) async throws(SessionStoreError) {
        throw .unimplemented
    }

    /// Interrupts the running turn. Not implemented before T10.
    public func interrupt(_ id: SessionID) async throws(SessionStoreError) {
        throw .unimplemented
    }

    /// Stops the process of a session. Not implemented before T11.
    public func stop(_ id: SessionID) async {}

    /// Starts the session again with its CLI id. Not implemented before T10.
    public func resume(_ id: SessionID) async throws(SessionStoreError) {
        throw .unimplemented
    }

    /// Clears the turn end, error and crash markers (D12). Not implemented before T10.
    public func acknowledge(_ id: SessionID) {}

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

    // MARK: - Pipeline

    /// Starts the process for a session. A launch failure is logged as `launchFailed`, not thrown.
    private func launch(_ request: LaunchRequest, id: SessionID) async {
        guard let entry = entries[id] else { return }
        let launched: LaunchedSession
        do {
            launched = try await launcher.launch(request)
        } catch {
            record(.launchFailed(LaunchFailure(message: "Claude could not be started: \(error)")), in: entry)
            return
        }
        entry.handle = launched.handle
        entry.usedFallbackShell = launched.usedFallbackShell
        // Subscribe before start, so that no event of the process is lost.
        let events = launched.handle.subscribe()
        entry.pipeline = Task { [weak self] in
            for await event in events {
                await self?.ingest(event, id: id)
            }
            await self?.pipelineEnded(id: id)
        }
        launched.handle.start()
    }

    private func ingest(_ event: AgentEvent, id: SessionID) {
        guard let entry = entries[id] else { return }
        record(redactor.redact(event), in: entry)
    }

    private func pipelineEnded(id: SessionID) {
        guard let entry = entries[id] else { return }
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
        let saved = persistMetadataIfChanged(entry, event: event)
        broadcast.yield(.snapshot(snapshot(entry)))

        var warnings: [AgentError] = []
        if !logged {
            warnings.append(AgentError(message: "Writing the session log failed.", code: "host.logWriteFailed"))
        }
        if !saved {
            warnings.append(AgentError(message: "Writing the session metadata failed.", code: "host.metadataWriteFailed"))
        }
        for warning in warnings {
            entry.sequence += 1
            let warningRecord = AgentEventRecord(timestamp: clock(), event: .agentError(warning))
            broadcast.yield(.record(id, sequence: entry.sequence, warningRecord))
        }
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
    private func persistMetadataIfChanged(_ entry: Entry, event: AgentEvent) -> Bool {
        var updated = entry.metadata
        updated.update(from: entry.state, at: clock())
        if case .sessionInfo(let info) = event, info.sessionId != nil {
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
}
