import Foundation
import Synchronization

/// Answers the control commands over the real `SessionStore` (D17). The service is the policy layer: every rule of the
/// channel that is not about the socket is checked here, and it calls only the store's ordinary entry points.
public final class SessionControlService: ControlHandler {
    /// Who made the call. A hosted caller is a Sylvr session found in the process tree (best effort, R11).
    struct Caller: Sendable, Hashable {
        /// The hosted session, nil for a call from outside Sylvr.
        let session: SessionID?
        /// The canonical project of the hosted session. nil when that session can no longer be read.
        let project: String?
        /// True when the process of the caller is unknown (no pid). Such a caller reaches no project (fail closed).
        var unidentified = false

        static let outside = Caller(session: nil, project: nil)
        static let unknown = Caller(session: nil, project: nil, unidentified: true)
    }

    private let store: SessionStore
    private let dataRoot: URL
    private let instructions: @Sendable (Project) -> SessionInstructions?
    private let isTrusted: @Sendable (Project, SessionInstructions) -> Bool
    private let home: String
    private let now: @Sendable () -> Date
    private let ancestry: @Sendable (pid_t) -> [pid_t]
    private let startsPerMinute: Int
    private let sendsPerMinute: Int
    /// The accepted starts of the last minute (R10). A start that fails before it has an effect gives its slot back.
    private let starts = Mutex<[Admission]>([])
    /// The accepted messages of the last minute (R10). Refused or failed messages give their slot back.
    private let sends = Mutex<[Admission]>([])

    /// One accepted control action in a window of the last minute.
    private struct Admission: Sendable {
        let id: UUID
        let at: Date
    }

    public init(store: SessionStore, dataRoot: URL,
                instructions: @escaping @Sendable (Project) -> SessionInstructions?,
                isTrusted: @escaping @Sendable (Project, SessionInstructions) -> Bool,
                home: String = NSHomeDirectory(),
                now: @escaping @Sendable () -> Date = { Date() },
                ancestry: @escaping @Sendable (pid_t) -> [pid_t] = ProcessAncestry.chain(from:),
                startsPerMinute: Int = 5,
                sendsPerMinute: Int = 30) {
        self.store = store
        self.dataRoot = dataRoot
        self.instructions = instructions
        self.isTrusted = isTrusted
        self.home = home
        self.now = now
        self.ancestry = ancestry
        self.startsPerMinute = startsPerMinute
        self.sendsPerMinute = sendsPerMinute
    }

    public func handle(_ request: ControlRequest, from peer: ControlPeer) async -> ControlResponse {
        do throws(ControlError) {
            switch request {
            case .list:
                return .ok(.sessions(try await list(from: peer)))
            case .read(let read):
                return .ok(try await readRecords(read, from: peer))
            case .start(let start):
                return .ok(try await startSession(start, from: peer))
            case .send(let send):
                return .ok(try await sendMessage(send, from: peer))
            }
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Commands

    private func list(from peer: ControlPeer) async throws(ControlError) -> [ControlSessionSummary] {
        let caller = await callerScope(of: peer)
        return await store.snapshots()
            .filter { mayAccess(project: $0.metadata.project.path, from: caller) }
            .map { ControlSessionSummary(snapshot: $0) }
    }

    private func readRecords(_ read: ControlRead, from peer: ControlPeer) async throws(ControlError) -> ControlResult {
        let caller = await callerScope(of: peer)
        guard let snapshot = await store.snapshots().first(where: { $0.id == read.session }) else {
            throw ControlError(.unknownSession, "No session with this id.")
        }
        guard mayAccess(project: snapshot.metadata.project.path, from: caller) else {
            throw ControlError(.crossProject, "A hosted agent can only read sessions of its own project.")
        }
        let loaded: LoadedTranscript
        do {
            loaded = try await store.transcript(read.session)
        } catch {
            throw Self.controlError(for: error)
        }
        let records = ControlRecordFilter.apply(loaded.contents.records, tail: read.tail, includeAll: read.includeAll)
        return .records(session: read.session, records: records,
                        truncatedHead: loaded.contents.truncatedHead, skippedLines: loaded.contents.skippedLines)
    }

    /// Starts a session through the UI's create path (R4). Project instructions are used only when the project already
    /// trusts them; trust is read here and never written (R2).
    private func startSession(_ start: ControlStart, from peer: ControlPeer) async throws(ControlError) -> ControlResult {
        let caller = await callerScope(of: peer)
        let project: Project
        do throws(ControlError) {
            project = try validatedProject(start.project)
        } catch {
            // A hosted caller learns nothing about the path: every refusal reads as the project boundary (R16).
            guard caller.session == nil, !caller.unidentified else {
                throw ControlError(.crossProject, "A hosted agent can only start sessions in its own project.")
            }
            throw error
        }
        guard mayAccess(project: project.path, from: caller) else {
            throw ControlError(.crossProject, "A hosted agent can only start sessions in its own project.")
        }
        let name = try validatedName(start.name)
        let slot = try admit(starts, limit: startsPerMinute,
                             refusal: "Too many sessions were started in the last minute. Wait and try again.")

        var passed: SessionInstructions?
        var use = InstructionsUse.none
        if let configured = instructions(project) {
            if isTrusted(project, configured) {
                passed = configured
                use = .applied
            } else {
                use = .notTrusted
            }
        }
        let id: SessionID
        do {
            id = try await store.create(project: project, name: name, model: start.model, instructions: passed,
                                        control: ControlOrigin(callerSession: caller.session))
        } catch {
            // Nothing was created, so the start does not count (R10).
            release(slot, from: starts)
            throw Self.controlError(for: error)
        }
        guard let snapshot = await store.snapshots().first(where: { $0.id == id }) else {
            throw ControlError(.internalError, "The new session is not listed.")
        }
        return .started(session: ControlSessionSummary(snapshot: snapshot), instructions: use)
    }

    /// Sends a message as the user would type it in the composer, without skill expansion (R8). A stopped session is
    /// resumed; a session that cannot take input right now is busy (R14). The caller is labelled, not trusted (R7).
    private func sendMessage(_ send: ControlSend, from peer: ControlPeer) async throws(ControlError) -> ControlResult {
        guard !send.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ControlError(.emptyText, "The message is empty.")
        }
        guard send.text.utf8.count <= ControlProtocol.maxTextBytes else {
            throw ControlError(.textTooLong, "The message is larger than \(ControlProtocol.maxTextBytes) bytes.")
        }
        let caller = await callerScope(of: peer)
        guard let snapshot = await store.snapshots().first(where: { $0.id == send.session }) else {
            throw ControlError(.unknownSession, "No session with this id.")
        }
        if caller.session == send.session {
            throw ControlError(.selfTarget, "A session cannot send a message to itself.")
        }
        guard mayAccess(project: snapshot.metadata.project.path, from: caller) else {
            throw ControlError(.crossProject, "A hosted agent can only message sessions of its own project.")
        }
        try checkCanTakeInput(snapshot)
        let slot = try admit(sends, limit: sendsPerMinute,
                             refusal: "Too many messages were sent in the last minute. Wait and try again.")
        var sender: String?
        if let session = caller.session {
            let name = await store.snapshots().first(where: { $0.id == session })?.metadata.name
            sender = name ?? session.description
        }
        do {
            try await store.send(Self.labelled(send.text, sender: sender),
                                 skill: nil, control: ControlOrigin(callerSession: caller.session), to: send.session)
        } catch {
            release(slot, from: sends)
            throw Self.controlError(for: error)
        }
        return .sent(session: send.session, resumed: !snapshot.hasLiveProcess)
    }

    /// The busy rules of `send`, checked on the snapshot. A pending request and a running turn block the message; a
    /// stopped session is resumed by the store, and only a session without any CLI id is refused.
    func checkCanTakeInput(_ snapshot: SessionSnapshot) throws(ControlError) {
        let busy = ControlError(.sessionBusy, "The session is busy. Wait until it is idle and try again.")
        guard snapshot.pendingRequests.isEmpty else { throw busy }
        switch snapshot.status {
        case .starting, .idle, .needsYou(.turnEnded):
            return
        case .running, .stopping, .needsYou(.permission), .needsYou(.question):
            throw busy
        case .stopped, .needsYou(.crashed), .needsYou(.error):
            guard snapshot.canSend else {
                throw ControlError(.notResumable, "The session has no CLI id and cannot be resumed.")
            }
        }
    }

    /// An absolute path to an existing folder, canonical (D10), outside the protected folders and the data root (R12).
    private func validatedProject(_ path: String) throws(ControlError) -> Project {
        let invalid = ControlError(.invalidProject, "The project must be an existing absolute folder.")
        guard path.hasPrefix("/") else { throw invalid }
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { throw invalid }
        let project = Project(directory: URL(filePath: path, directoryHint: .isDirectory))
        let protected = ControlError(.protectedProject, "This folder is protected and cannot be used for a session.")
        guard !ProtectedLocations.isProtected(project.path, home: home) else { throw protected }
        // realpath(3) keeps `/System/Volumes/Data`, so both forms of the data root and of the project are compared (R12).
        let root = ProtectedLocations.withoutDataVolume(Project(directory: dataRoot).path)
        let candidate = ProtectedLocations.withoutDataVolume(project.path)
        guard candidate != root, !candidate.hasPrefix(root + "/") else { throw protected }
        return project
    }

    /// Trims the name; empty means no name. At most 120 characters, no control characters or line breaks (R10).
    private func validatedName(_ raw: String?) throws(ControlError) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count <= ControlProtocol.maxNameCharacters,
              trimmed.utf8.count <= ControlProtocol.maxNameBytes,
              trimmed.unicodeScalars.count <= ControlProtocol.maxNameBytes,
              !trimmed.unicodeScalars.contains(where: { Self.invisibleCategories.contains($0.properties.generalCategory) }) else {
            throw ControlError(.invalidName, "The name must be at most 120 characters and must not contain line breaks.")
        }
        return trimmed
    }

    /// Control characters, line and paragraph separators, and format characters such as bidi overrides and zero-width
    /// spaces. A name with any of them could disguise a session in the sidebar (L2).
    private static let invisibleCategories: Set<Unicode.GeneralCategory> = [
        .control, .format, .lineSeparator, .paragraphSeparator,
    ]

    /// Takes a slot in the window of the last minute (R10). The slot is handed back with `release` when the action fails
    /// before it has any effect, so a refused or failed action does not count.
    private func admit(_ window: borrowing Mutex<[Admission]>, limit: Int, refusal: String) throws(ControlError) -> UUID {
        let current = now()
        let id = UUID()
        let allowed = window.withLock { recent -> Bool in
            recent = recent.filter { current.timeIntervalSince($0.at) < 60 }
            guard recent.count < limit else { return false }
            recent.append(Admission(id: id, at: current))
            return true
        }
        guard allowed else { throw ControlError(.rateLimited, refusal) }
        return id
    }

    private func release(_ id: UUID, from window: borrowing Mutex<[Admission]>) {
        window.withLock { recent in recent.removeAll { $0.id == id } }
    }

    // MARK: - Caller and project boundary (R11, R16)

    /// The caller of a request, from its process tree. Best effort: a call from outside Sylvr has no hosted session.
    func callerScope(of peer: ControlPeer) async -> Caller {
        guard let pid = peer.pid else { return .unknown }
        let chain = peer.ancestry ?? ancestry(pid)
        guard let session = await store.session(forAnyProcessIn: chain) else {
            return .outside
        }
        let project = await store.snapshots().first(where: { $0.id == session })?.metadata.project.path
        return Caller(session: session, project: project)
    }

    /// R16: a hosted caller reaches only sessions of its own project. A hosted caller whose project is unknown reaches
    /// nothing, because `nil` never equals a project path. A caller whose process is unknown reaches nothing either.
    func mayAccess(project: String, from caller: Caller) -> Bool {
        if caller.unidentified { return false }
        guard caller.session != nil else { return true }
        return caller.project == project
    }

    /// The text the agent receives. It says that the message came through the control channel and not from the user,
    /// so the agent can tell it apart from the composer. A label is a hint to the model, not a guarantee.
    static func labelled(_ text: String, sender: String?) -> String {
        let origin = sender.map { "Message from Sylvr session \"\($0)\" via Sylvr ctl" } ?? "Message via Sylvr ctl"
        return "[\(origin), not from the user]\n\(text)"
    }

    static func controlError(for error: SessionStoreError) -> ControlError {
        switch error {
        case .unknownSession:
            ControlError(.unknownSession, "No session with this id.")
        case .busy:
            ControlError(.sessionBusy, "The session is busy.")
        case .notResumable:
            ControlError(.notResumable, "The session cannot be resumed.")
        case .storage:
            ControlError(.storage, "The session storage failed.")
        case .agent(let message):
            ControlError(.agent, message)
        case .notRunning:
            ControlError(.agent, "The session is not running.")
        }
    }
}
