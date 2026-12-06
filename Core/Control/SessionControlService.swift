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

        static let outside = Caller(session: nil, project: nil)
    }

    private let store: SessionStore
    private let dataRoot: URL
    private let instructions: @Sendable (Project) -> SessionInstructions?
    private let isTrusted: @Sendable (Project, SessionInstructions) -> Bool
    private let home: String
    private let now: @Sendable () -> Date
    private let ancestry: @Sendable (pid_t) -> [pid_t]
    private let startsPerMinute: Int
    /// The times of the accepted starts of the last minute (R10).
    private let starts = Mutex<[Date]>([])

    public init(store: SessionStore, dataRoot: URL,
                instructions: @escaping @Sendable (Project) -> SessionInstructions?,
                isTrusted: @escaping @Sendable (Project, SessionInstructions) -> Bool,
                home: String = NSHomeDirectory(),
                now: @escaping @Sendable () -> Date = { Date() },
                ancestry: @escaping @Sendable (pid_t) -> [pid_t] = ProcessAncestry.chain(from:),
                startsPerMinute: Int = 5) {
        self.store = store
        self.dataRoot = dataRoot
        self.instructions = instructions
        self.isTrusted = isTrusted
        self.home = home
        self.now = now
        self.ancestry = ancestry
        self.startsPerMinute = startsPerMinute
    }

    public func handle(_ request: ControlRequest, from peer: ControlPeer) async -> ControlResponse {
        do throws(ControlError) {
            switch request {
            case .list:
                return .ok(.sessions(try await list(from: peer)))
            case .read(let read):
                return .ok(try await readRecords(read, from: peer))
            case .start, .send:
                throw ControlError(.internalError, "This command is not implemented yet.")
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

    // MARK: - Caller and project boundary (R11, R16)

    /// The caller of a request, from its process tree. Best effort: a call from outside Sylvr has no hosted session.
    func callerScope(of peer: ControlPeer) async -> Caller {
        guard let pid = peer.pid, let session = await store.session(forAnyProcessIn: ancestry(pid)) else {
            return .outside
        }
        let project = await store.snapshots().first(where: { $0.id == session })?.metadata.project.path
        return Caller(session: session, project: project)
    }

    /// R16: a hosted caller reaches only sessions of its own project. A hosted caller whose project is unknown reaches
    /// nothing, because `nil` never equals a project path.
    func mayAccess(project: String, from caller: Caller) -> Bool {
        guard caller.session != nil else { return true }
        return caller.project == project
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
