import Darwin
import Foundation
import os
import Synchronization

/// Error of a `SessionStore` call.
public enum SessionStoreError: Error, Sendable, Hashable {
    case unknownSession(SessionID), notResumable(SessionID), busy(SessionID), notRunning(SessionID)
    case agent(String), storage(StorageError)
}

/// Owns the sessions of the app: one pipeline per running process, the persisted metadata and logs, and the
/// `SessionUpdate`s for the UI. Every event is redacted, logged, and reduced before it is published.
public actor SessionStore {
    /// Per-session state held by the actor. A class, because the actor mutates it in place.
    private final class Entry {
        var metadata: SessionMetadata
        var state: SessionState
        /// Opened on first use for a restored session; nil until then.
        var log: SessionLogWriter?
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
        /// True once the log has reached its size limit. Records are still published, but not logged (S6).
        var logFull = false
        /// True once `host.unknownModel` was published for this session by this store instance (S6).
        var warnedUnknownModel = false
        /// Request ids that an automatic allow (D15) is answering. They are left out of the status, the snapshot and
        /// the metadata until the request is resolved, the turn ends or the process exits.
        var autoResolving: Set<String> = []
        /// The pid of the live process, nil when none runs. Used to find the session of a caller (D17).
        var processID: pid_t?
        /// Set synchronously when a message is accepted, until the turn ends, the process exits or the launch fails.
        /// `canSend` alone lags behind: the status changes only when the `userMessage` event is ingested, so a second
        /// send that arrives in between would otherwise join the first turn.
        var turnPending = false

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
    /// Opens the log of a session. Tests replace it with a writer whose appends fail.
    private let openLog: @Sendable (URL) throws(StorageError) -> SessionLogWriter
    /// The size limit of a log, used by `restore()` to tell whether a log is already full (S6).
    private let logLimit: Int
    /// How long `delete(_:)` waits for the pipeline of a session to end before it throws `busy`.
    private let deleteWaitTimeout: Duration
    /// The rules and the blocklist (S7). nil: no request is ever answered automatically.
    private let rules: RuleBook?
    /// Composes the project instructions of a project again, for a resumed session whose prompt file is missing (D16).
    /// nil: such a session resumes without instructions.
    private let instructionsSource: (@Sendable (Project) -> SessionInstructions?)?
    /// How long a model switch may wait for the CLI before the model is kept (S8).
    private let modelSwitchTimeout: Duration
    /// How long an automatic allow may take before the request is returned to the user (D15).
    private let autoAllowTimeout: Duration
    /// The path resolver of the rules. A real volume can hang, so it is only called off the actor (B3).
    private let pathResolver: any RulePathResolver
    /// How long one rule evaluation may take before the request asks the user (B3).
    private let ruleEvaluationTimeout: Duration
    private let broadcast = Broadcast<SessionUpdate>()
    /// The newest rate limit event of any session (S8). Memory only.
    private var usage: UsageState?
    private var entries: [SessionID: Entry] = [:]
    /// Metadata files the last `restore()` skipped: unreadable, undecodable, or with an id that differs from the name.
    public private(set) var skippedOnRestore = 0

    public init(directory: SessionDirectory, launcher: any AgentLauncher, redactor: CredentialRedactor,
                now: @escaping @Sendable () -> Date = { Date() },
                deleteWaitTimeout: Duration = .seconds(10), rules: RuleBook? = nil,
                instructionsSource: (@Sendable (Project) -> SessionInstructions?)? = nil,
                modelSwitchTimeout: Duration = .seconds(10)) {
        self.directory = directory
        self.launcher = launcher
        self.redactor = redactor
        self.clock = now
        self.openLog = { url throws(StorageError) in try SessionLogWriter(url: url) }
        self.logLimit = SessionLogWriter.defaultLimit
        self.deleteWaitTimeout = deleteWaitTimeout
        self.rules = rules
        self.instructionsSource = instructionsSource
        self.modelSwitchTimeout = modelSwitchTimeout
        self.autoAllowTimeout = .seconds(5)
        self.pathResolver = RealpathResolver()
        self.ruleEvaluationTimeout = .seconds(2)
    }

    /// Internal seam for tests: `openLog` replaces `SessionLogWriter(url:)`. `logLimit` must be the limit that
    /// `openLog` applies, because `restore()` uses it to tell whether a log is already full.
    init(directory: SessionDirectory, launcher: any AgentLauncher, redactor: CredentialRedactor,
         now: @escaping @Sendable () -> Date, openLog: @escaping @Sendable (URL) throws(StorageError) -> SessionLogWriter,
         logLimit: Int = SessionLogWriter.defaultLimit, deleteWaitTimeout: Duration = .seconds(10),
         rules: RuleBook? = nil, autoAllowTimeout: Duration = .seconds(5),
         instructionsSource: (@Sendable (Project) -> SessionInstructions?)? = nil,
         modelSwitchTimeout: Duration = .seconds(10),
         pathResolver: any RulePathResolver = RealpathResolver(),
         ruleEvaluationTimeout: Duration = .seconds(2)) {
        self.directory = directory
        self.launcher = launcher
        self.redactor = redactor
        self.clock = now
        self.openLog = openLog
        self.logLimit = logLimit
        self.deleteWaitTimeout = deleteWaitTimeout
        self.rules = rules
        self.instructionsSource = instructionsSource
        self.modelSwitchTimeout = modelSwitchTimeout
        self.autoAllowTimeout = autoAllowTimeout
        self.pathResolver = pathResolver
        self.ruleEvaluationTimeout = ruleEvaluationTimeout
    }

    /// A stream of the updates from now on. Subscribe before `restore()` or `create(project:name:)`.
    public nonisolated func updates() -> AsyncStream<SessionUpdate> {
        broadcast.subscribe()
    }

    // MARK: - Commands

    /// Loads the metadata of every session (D5). A running or stopped session comes back `stopped`; `needsYou(crashed)`
    /// and `needsYou(error)` are kept. A metadata file that cannot be read or decoded (for example an orphan log
    /// without metadata) or whose `id` differs from its file name is skipped, and counted in `skippedOnRestore`.
    /// No process starts. Throws `.storage` only if the sessions folder cannot be listed.
    public func restore() throws(SessionStoreError) -> [SessionSnapshot] {
        // Best effort: leftovers that cannot be removed are skipped or retried at the next start.
        _ = try? directory.sweepLeftovers()
        let ids: [SessionID]
        do {
            ids = try directory.sessionIDs()
        } catch {
            throw .storage(error)
        }
        var restored: [SessionSnapshot] = []
        var skipped = 0
        for id in ids {
            let metadata: SessionMetadata
            do {
                metadata = try MetadataFile.read(id, in: directory)
            } catch {
                skipped += 1
                continue
            }
            guard metadata.id == id else {
                skipped += 1
                continue
            }
            let state = SessionState.restored(status: metadata.status, cliSessionId: metadata.cliSessionId)
            let entry = Entry(metadata: metadata, state: state, log: nil)
            entry.logFull = Self.logIsFull(at: directory.logURL(for: id), limit: logLimit)
            entries[id] = entry
            restored.append(snapshot(entry))
        }
        skippedOnRestore = skipped
        return restored
    }

    /// Opens the log, writes the metadata (status starting, `pendingCliSessionId` a fresh UUID; the log is removed again
    /// if this fails), and launches with `newCliSessionId`. Throws `.storage` if the log or the metadata cannot be
    /// written; nothing is launched then.
    /// A launch failure does not throw: the session exists with `needsYou(error)` and a logged `launchFailed`.
    /// With `instructions`, the prompt file is written first (0600, `launch/<id>.md`) and passed on every launch of the
    /// session (S8, D16); if the file cannot be written, nothing is launched.
    public func create(project: Project, name: String?, model: ClaudeModel? = nil,
                       instructions: SessionInstructions? = nil,
                       control: ControlOrigin? = nil) async throws(SessionStoreError) -> SessionID {
        let id = SessionID()
        let pending = UUID().uuidString.lowercased()
        let metadata = SessionMetadata(
            id: id,
            name: name.flatMap { $0.isEmpty ? nil : $0 },
            project: project,
            agentKind: .claude,
            pendingCliSessionId: pending,
            model: model?.rawValue,
            status: .starting,
            createdAt: clock(),
            usesProjectInstructions: instructions == nil ? nil : true,
            instructionsDigest: instructions?.digest,
            control: control
        )
        let log: SessionLogWriter
        do {
            log = try openLog(directory.logURL(for: id))
        } catch {
            throw .storage(error)
        }
        var promptPath: String?
        if let instructions {
            do {
                promptPath = try LaunchPromptFile.write(instructions.text, for: id, in: directory)
            } catch {
                log.close()
                _ = unlink(directory.logURL(for: id).path(percentEncoded: false))
                throw .storage(error)
            }
        }
        do {
            try MetadataFile.write(metadata, in: directory)
        } catch {
            log.close()
            // Best effort: without metadata the log is an orphan, which restore skips anyway.
            _ = unlink(directory.logURL(for: id).path(percentEncoded: false))
            try? LaunchPromptFile.remove(for: id, in: directory)
            throw .storage(error)
        }
        let entry = Entry(metadata: metadata, state: SessionState(), log: log)
        entries[id] = entry
        // `launch` publishes the first snapshot, with the process already marked as live.
        await launch(
            LaunchRequest(project: project, newCliSessionId: pending, model: model, appendSystemPromptFile: promptPath),
            id: id
        )
        return id
    }

    /// Switches the model of a session (S8). Idle sessions only (`busy` otherwise). Without a process only the stored
    /// model changes, and the next launch uses it. With a process the CLI confirms the switch first; the model changes
    /// only then, and `modelChanged` is logged. A refusal or a timeout keeps the model and publishes
    /// `host.modelSwitchFailed`.
    public func switchModel(_ id: SessionID, to model: ClaudeModel) async throws(SessionStoreError) {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        guard !entry.launching else { throw .busy(id) }
        let previous = entry.metadata.model
        guard previous != model.rawValue else { return }
        guard let handle = entry.handle else {
            setStoredModel(model, entry)
            return
        }
        guard snapshot(entry).canSend else { throw .busy(id) }
        switch await withModelSwitchTimeout(handle, model) {
        case .success:
            setStoredModel(model, entry)
            record(.modelChanged(ModelChange(from: previous, to: model.rawValue)), in: entry)
        case .failure, nil:
            publishWarning(.init(message: "The model could not be switched.", code: HostNoticeCode.modelSwitchFailed.rawValue), entry)
        }
    }

    /// Stores the model of a session and writes the metadata. A failed write keeps the old model in memory and in the
    /// file, and publishes `host.metadataWriteFailed`.
    private func setStoredModel(_ model: ClaudeModel, _ entry: Entry) {
        let previous = entry.metadata.model
        entry.metadata.model = model.rawValue
        do {
            try MetadataFile.write(entry.metadata, in: directory)
        } catch {
            entry.metadata.model = previous
            publishWarning(.init(message: "Writing the session metadata failed.", code: HostNoticeCode.metadataWriteFailed.rawValue), entry)
            return
        }
        broadcast.yield(.snapshot(snapshot(entry)))
    }

    /// The switch of a live process, or `nil` if it does not finish within `modelSwitchTimeout`.
    private func withModelSwitchTimeout(_ handle: any AgentSessionHandle, _ model: ClaudeModel) async -> Result<String, any Error>? {
        let timeout = modelSwitchTimeout
        return await withCheckedContinuation { (continuation: CheckedContinuation<Result<String, any Error>?, Never>) in
            let once = ResumeOnce(continuation)
            Task {
                do {
                    once.resume(returning: .success(try await handle.setModel(model)))
                } catch {
                    once.resume(returning: .failure(error))
                }
            }
            Task {
                try? await Task.sleep(for: timeout)
                once.resume(returning: nil)
            }
        }
    }

    /// Sends a prompt. With no live process, the session is started first (`--resume` with the CLI id, or
    /// `--session-id` with the pending id if the CLI never reported one). Refused with `busy` unless `canSend`.
    /// `skill` labels the message in the log (S8); `control` marks a message from the control channel (D17). `prompt`
    /// is sent as it is. A control message that resumes a stopped session is preceded by a logged notice.
    public func send(_ prompt: String, skill: SkillUse? = nil, control: ControlOrigin? = nil,
                     to id: SessionID) async throws(SessionStoreError) {
        let wasLive = entries[id]?.handle != nil
        let handle = try await liveHandle(for: id)
        guard let entry = entries[id] else { throw .unknownSession(id) }
        // No suspension between the check in `liveHandle` and this mark: a concurrent send is refused from here on.
        entry.turnPending = true
        if control != nil, !wasLive {
            record(.hostNotice(AgentError(
                message: "Die Session war gestoppt und wurde über die CLI fortgesetzt.",
                code: HostNoticeCode.resumedFromControl.rawValue)), in: entry)
        }
        do {
            try await forward { try await handle.send(prompt: prompt, skill: skill, control: control) }
        } catch {
            entry.turnPending = false
            throw error
        }
    }

    /// The live session whose process is the nearest of the given pids, if any (D17: who made a control call).
    /// `pids` runs from the caller outwards, so the first match is the nearest ancestor. Deterministic even when
    /// several sessions match.
    public func session(forAnyProcessIn pids: [pid_t]) -> SessionID? {
        let live = entries.values.filter { $0.handle != nil }
        for pid in pids {
            if let entry = live.first(where: { $0.processID == pid }) {
                return entry.metadata.id
            }
        }
        return nil
    }

    /// The snapshots of all sessions of this store, ordered by creation time and then by id (D17, `list`).
    public func snapshots() -> [SessionSnapshot] {
        entries.values.map { snapshot($0) }.sorted { lhs, rhs in
            if lhs.metadata.createdAt != rhs.metadata.createdAt {
                return lhs.metadata.createdAt < rhs.metadata.createdAt
            }
            return lhs.id.description < rhs.id.description
        }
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

    /// Stops the process of a session (D5). Returns once the stop was requested; `processExited` follows on the
    /// event stream.
    public func stop(_ id: SessionID) async {
        guard let handle = entries[id]?.handle else { return }
        await handle.stopSession()
    }

    /// Starts a stopped or crashed session again through its CLI id. Refused with `busy` while a process runs.
    public func resume(_ id: SessionID) async throws(SessionStoreError) {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        guard !snapshot(entry).hasLiveProcess else { throw .busy(id) }
        _ = try await startProcess(id)
    }

    /// Clears the turn end, error and crash markers the user has seen (D12). Pending requests stay.
    public func acknowledge(_ id: SessionID) {
        guard let entry = entries[id] else { return }
        entry.state.acknowledge()
        if !persistMetadataIfChanged(entry, movesPendingId: false) {
            publishWarning(.init(message: "Writing the session metadata failed.", code: HostNoticeCode.metadataWriteFailed.rawValue), entry)
        }
        broadcast.yield(.snapshot(snapshot(entry)))
    }

    /// Stops every running session in parallel (D5). Returns only after each pipeline has logged `processExited` and
    /// persisted the final metadata, or after `timeout`. Sessions that are not finished by then keep their last
    /// persisted status.
    public func stopAll(timeout: Duration) async {
        let running: [(any AgentSessionHandle, Task<Void, Never>?)] = entries.values.compactMap { entry in
            entry.handle.map { ($0, entry.pipeline) }
        }
        guard !running.isEmpty else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = ResumeOnce(continuation)
            Task {
                await withTaskGroup(of: Void.self) { group in
                    for (handle, pipeline) in running {
                        group.addTask {
                            await handle.stopSession()
                            await pipeline?.value
                        }
                    }
                }
                once.resume()
            }
            Task {
                // Only a cancelled sleep ends early, and this task is never cancelled.
                try? await Task.sleep(for: timeout)
                once.resume()
            }
        }
    }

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

    /// Deletes a session and its files (D6). Refused with `busy` while a process runs or starts, and until the
    /// pipeline of the last process has ended. The metadata is removed first: if that fails the session stays as it
    /// was. A deleted session is not restored (D5). Failures of the log and tmp files are logged, not thrown.
    public func delete(_ id: SessionID) async throws(SessionStoreError) {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        guard entry.handle == nil, !entry.launching else { throw .busy(id) }
        while let pipeline = entry.pipeline {
            guard await pipelineEnds(pipeline, within: deleteWaitTimeout) else { throw .busy(id) }
            guard entries[id] === entry, entry.handle == nil, !entry.launching else { throw .busy(id) }
        }
        // No suspension point from here to the removal of the entry.
        let failures: [StorageError]
        do {
            failures = try directory.removeFiles(for: id)
        } catch {
            throw .storage(error)
        }
        do {
            try LaunchPromptFile.remove(for: id, in: directory)
        } catch {
            Self.logger.error("Removing the prompt file failed: \(String(describing: error), privacy: .public)")
        }
        entry.log?.close()
        entry.log = nil
        for failure in failures {
            Self.logger.error("Removing a session file failed: \(String(describing: failure), privacy: .public)")
        }
        entries[id] = nil
        broadcast.yield(.removed(id))
    }

    private static let logger = Logger(subsystem: "agent-monitor-whip", category: "storage")

    /// Waits until `pipeline` has ended. Returns false if `timeout` passes first. The pipeline is neither cancelled nor
    /// awaited any further then: the waiting task only ends with the pipeline, so a stuck pipeline does not block the caller.
    private func pipelineEnds(_ pipeline: Task<Void, Never>, within timeout: Duration) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = ResumeOnce(continuation)
            let sleeper = Task {
                // Cancelled when the pipeline ends first; a cancelled sleep then resumes nothing new.
                try? await Task.sleep(for: timeout)
                once.resume(returning: false)
            }
            Task {
                await pipeline.value
                once.resume(returning: true)
                sleeper.cancel()
            }
        }
    }

    /// The log of a session, read from disk, with the store's current sequence for it.
    public func transcript(
        _ id: SessionID, tailBytes: Int = SessionLogReader.tailBytes
    ) throws(SessionStoreError) -> LoadedTranscript {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        do {
            let contents = try SessionLogReader.read(url: directory.logURL(for: id), maxBytes: tailBytes)
            return LoadedTranscript(contents: contents, sequence: entry.sequence)
        } catch {
            throw .storage(error)
        }
    }

    /// The window of the log that ends at `offset` (#8). The log is append-only, so the window never changes.
    public func olderTranscript(
        _ id: SessionID, before offset: Int, maxBytes: Int = SessionLogReader.tailBytes
    ) throws(SessionStoreError) -> SessionLogWindow {
        guard entries[id] != nil else { throw .unknownSession(id) }
        do {
            return try SessionLogReader.readWindow(url: directory.logURL(for: id), end: offset, maxBytes: maxBytes)
        } catch {
            throw .storage(error)
        }
    }

    // MARK: - Process start

    /// The live process of a session, started first if it has none.
    private func liveHandle(for id: SessionID) async throws(SessionStoreError) -> any AgentSessionHandle {
        guard let entry = entries[id] else { throw .unknownSession(id) }
        if let handle = entry.handle {
            guard snapshot(entry).canSend, !entry.turnPending else { throw .busy(id) }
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
        if entry.log == nil {
            do {
                entry.log = try openLog(directory.logURL(for: id))
            } catch {
                throw .storage(error)
            }
        }
        let request = LaunchRequest(
            project: entry.metadata.project,
            newCliSessionId: cliId == nil ? pendingId : nil,
            resumeCliSessionId: cliId,
            model: launchModel(for: entry),
            appendSystemPromptFile: promptFileForLaunch(entry, id: id)
        )
        await launch(request, id: id)
        guard let handle = entry.handle else {
            throw .agent("Claude could not be started.")
        }
        return handle
    }

    /// The prompt file a launch of a session passes (D16). The file written at create is used as it is. If it is
    /// missing, the instructions are composed again and written only if their digest is the approved one; otherwise
    /// the session starts without instructions and `host.instructionsNotApplied` is published. Never silently.
    private func promptFileForLaunch(_ entry: Entry, id: SessionID) -> String? {
        guard entry.metadata.usesProjectInstructions == true else { return nil }
        let path = directory.promptFileURL(for: id).path(percentEncoded: false)
        var info = stat()
        if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
            return path
        }
        guard let recomposed = instructionsSource?(entry.metadata.project),
              recomposed.digest == entry.metadata.instructionsDigest else {
            publishWarning(.init(message: "The project instructions were not applied.", code: HostNoticeCode.instructionsNotApplied.rawValue), entry)
            return nil
        }
        do {
            return try LaunchPromptFile.write(recomposed.text, for: id, in: directory)
        } catch {
            publishWarning(.init(message: "The project instructions were not applied.", code: HostNoticeCode.instructionsNotApplied.rawValue), entry)
            return nil
        }
    }

    /// The stored model of a session. A value this version does not know starts without `--model` (the CLI default),
    /// and `host.unknownModel` is published once per store instance (S6).
    private func launchModel(for entry: Entry) -> ClaudeModel? {
        guard let stored = entry.metadata.model else { return nil }
        if let model = ClaudeModel(rawValue: stored) {
            return model
        }
        if !entry.warnedUnknownModel {
            entry.warnedUnknownModel = true
            publishWarning(.init(message: "The stored model is unknown.", code: HostNoticeCode.unknownModel.rawValue), entry)
        }
        return nil
    }

    /// Starts the process for a session. A launch failure is logged as `launchFailed`, not thrown. The session is
    /// live from the first snapshot of the launch until the launch has failed or the process handle is stored.
    private func launch(_ request: LaunchRequest, id: SessionID) async {
        guard let entry = entries[id] else { return }
        // The blocklist and the rules are read at the start of every session, not per request (S7).
        rules?.reload()
        entry.launching = true
        broadcast.yield(.snapshot(snapshot(entry)))
        let launched: LaunchedSession
        do {
            launched = try await launcher.launch(request)
        } catch {
            entry.launching = false
            // The message can carry the launcher's error text, so it is redacted like every other event.
            let failure = LaunchFailure(message: "Claude could not be started: \(error)")
            record(redactor.redact(.launchFailed(failure)), in: entry)
            return
        }
        // No suspension between clearing `launching` and storing the handle, so the session never looks dead here.
        entry.launching = false
        entry.generation += 1
        let generation = entry.generation
        entry.handle = launched.handle
        entry.processID = launched.processID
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

    /// One event of the pipeline. A permission request that a rule allows is answered here, by the host (D15): it is
    /// marked `autoResolving` before it is recorded, so it never shows as needs-you, and the pipeline waits for the
    /// answer before it reads the next event.
    private func ingest(_ event: AgentEvent, id: SessionID) async {
        guard let entry = entries[id] else { return }
        if case .rateLimit(let status) = event {
            let state = UsageState(status: status, receivedAt: clock(), sessionId: id)
            usage = state
            broadcast.yield(.usage(state))
        }
        let redacted = redactor.redact(event)
        guard let ruleBook = rules, case .permissionRequest(let request) = redacted else {
            record(redacted, in: entry)
            return
        }
        let context = RuleContext(project: entry.metadata.project, agentKind: entry.metadata.agentKind, resolver: pathResolver)
        // Off the actor (B3): the resolver can block on a hanging volume. The pipeline still awaits `ingest`, so the
        // order of this session's events holds; `delete` waits for the pipeline, so `entry` stays this session's entry.
        let verdict = await ruleBook.evaluate(request, context: context, within: ruleEvaluationTimeout)
        switch verdict {
        case .allow(let rule):
            entry.autoResolving.insert(request.id)
            record(redacted, in: entry)
            await answerAutomatically(request.id, rule: rule, id: id, entry: entry)
        case .ask(.evaluationTimedOut):
            record(redacted, in: entry)
            publishWarning(AgentError(message: "The rule check took too long.",
                                      code: HostNoticeCode.ruleEvaluationTimedOut.rawValue), entry)
        case .ask:
            record(redacted, in: entry)
        }
    }

    /// Asks the process for the automatic allow. Success leaves the marker in place: the `requestResolved` that the
    /// process publishes then clears it, so no needs-you appears in between. Failure returns the request to the user,
    /// with a host notice that is published but not logged (D15). A timeout cancels the attempt: a write that was
    /// still queued is then never written, and a write already on its way is awaited, so the request is never open
    /// while its write can still succeed.
    private func answerAutomatically(_ requestId: String, rule: AutoRule, id: SessionID, entry: Entry) async {
        let allowed: Bool
        if let handle = entry.handle {
            allowed = await Self.runAutoAllow(within: autoAllowTimeout) {
                try await handle.autoAllow(requestId, rule: rule)
            }
        } else {
            allowed = false
        }
        guard !allowed, entries[id] === entry, entry.autoResolving.contains(requestId) else { return }
        entry.autoResolving.remove(requestId)
        if !persistMetadataIfChanged(entry, movesPendingId: false) {
            publishWarning(.init(message: "Writing the session metadata failed.", code: HostNoticeCode.metadataWriteFailed.rawValue), entry)
        }
        broadcast.yield(.snapshot(snapshot(entry)))
        publishWarning(.init(message: "The auto rule could not be applied.", code: HostNoticeCode.autoRuleFailed.rawValue), entry)
    }

    /// Runs `body` and reports whether it finished without an error. After `timeout` the attempt is cancelled. The
    /// result is awaited: a cancelled body that did not write reports failure at once, and a write already in progress
    /// reports its own outcome, so no request is handed back while its write may still succeed.
    private static func runAutoAllow(within timeout: Duration, _ body: @escaping @Sendable () async throws -> Void) async -> Bool {
        let attempt = Task {
            do {
                try await body()
                return true
            } catch {
                return false
            }
        }
        let timer = Task {
            do {
                try await Task.sleep(for: timeout)
                attempt.cancel()
            } catch {
                // The attempt finished first and the timer was cancelled.
            }
        }
        let allowed = await attempt.value
        timer.cancel()
        return allowed
    }

    private func pipelineEnded(id: SessionID, generation: Int) {
        guard let entry = entries[id], entry.generation == generation else { return }
        entry.handle = nil
        entry.pipeline = nil
        broadcast.yield(.snapshot(snapshot(entry)))
    }

    /// One event, in one actor step: log, sequence, reduce, persist metadata if it changed, publish.
    /// A failed log append or metadata write publishes a `hostNotice` after the record. That error is not logged
    /// and does not change the state, so the session keeps running.
    private func record(_ event: AgentEvent, in entry: Entry) {
        let id = entry.metadata.id
        let stamped = AgentEventRecord(timestamp: clock(), event: event)
        let outcome = append(stamped, to: entry)
        entry.sequence += 1
        broadcast.yield(.record(id, sequence: entry.sequence, stamped))
        entry.state.apply(event)
        switch event {
        case .requestResolved(let resolution):
            entry.autoResolving.remove(resolution.requestId)
        case .turnEnded, .processExited, .launchFailed:
            entry.autoResolving.removeAll()
            entry.turnPending = false
        default:
            break
        }
        if case .processExited = event {
            entry.handle = nil
            entry.processID = nil
        }
        let movesPendingId: Bool
        if case .sessionInfo(let info) = event {
            movesPendingId = info.sessionId != nil
        } else {
            movesPendingId = false
        }
        let saved = persistMetadataIfChanged(entry, movesPendingId: movesPendingId)
        // The first refused record starts the limit notice. Later ones are published without a notice.
        let startsLimitNotice = outcome == .limitReached && !entry.logFull
        if outcome == .limitReached {
            entry.logFull = true
        }
        broadcast.yield(.snapshot(snapshot(entry)))

        switch outcome {
        case .logged:
            break
        case .failed:
            publishWarning(.init(message: "Writing the session log failed.", code: HostNoticeCode.logWriteFailed.rawValue), entry)
        case .limitReached:
            if startsLimitNotice {
                publishLimitMarker(entry)
            }
        }
        if !saved {
            publishWarning(.init(message: "Writing the session metadata failed.", code: HostNoticeCode.metadataWriteFailed.rawValue), entry)
        }
    }

    /// Logs and publishes the marker that says where the log stops (S6). Like `publishWarning`, it changes no state
    /// and writes no metadata. It uses the reserve above the limit, so it is logged at most once per log.
    private func publishLimitMarker(_ entry: Entry) {
        let marker = AgentEventRecord(timestamp: clock(), event: .hostNotice(AgentError(
            message: "The session log reached its size limit.", code: HostNoticeCode.logLimitReached.rawValue
        )))
        var logged = false
        if let log = entry.log {
            do {
                try log.appendLimitMarker(marker)
                logged = true
            } catch {
                logged = false
            }
        }
        entry.sequence += 1
        broadcast.yield(.record(entry.metadata.id, sequence: entry.sequence, marker))
        if !logged {
            publishWarning(.init(message: "Writing the session log failed.", code: HostNoticeCode.logWriteFailed.rawValue), entry)
        }
    }

    /// Publishes a `hostNotice` record that is not logged and does not change the state.
    private func publishWarning(_ error: AgentError, _ entry: Entry) {
        entry.sequence += 1
        let warning = AgentEventRecord(timestamp: clock(), event: .hostNotice(error))
        broadcast.yield(.record(entry.metadata.id, sequence: entry.sequence, warning))
    }

    private enum AppendOutcome: Equatable {
        case logged, failed, limitReached
    }

    private func append(_ record: AgentEventRecord, to entry: Entry) -> AppendOutcome {
        guard let log = entry.log else { return .failed }
        do {
            try log.append(record)
            return .logged
        } catch {
            if case .logLimitReached = error {
                return .limitReached
            }
            return .failed
        }
    }

    /// True if the log file holds `limit` bytes or more, or ends with the limit marker (S6): a log stopped by the limit
    /// can be far below it. A missing file is not full.
    private static func logIsFull(at url: URL, limit: Int) -> Bool {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0 else { return false }
        return Int(info.st_size) >= limit || SessionLogReader.lastRecordIsLimitMarker(at: url)
    }

    /// Copies status and CLI ids into the metadata and writes it, if one of them changed. A received `sessionInfo`
    /// moves the pending id into `cliSessionId` (OPEN-2). `true` if nothing changed or the write succeeded.
    private func persistMetadataIfChanged(_ entry: Entry, movesPendingId: Bool) -> Bool {
        var updated = entry.metadata
        updated.update(from: entry.state, at: clock(), ignoring: entry.autoResolving)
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
            status: entry.state.status(ignoring: entry.autoResolving),
            pendingRequests: entry.state.pendingRequests.filter { !entry.autoResolving.contains($0.id) },
            usedFallbackShell: entry.usedFallbackShell,
            hasLiveProcess: entry.handle != nil || entry.launching,
            logFull: entry.logFull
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
