import Foundation

/// The state of one session as the UI shows it: persisted metadata plus the derived status and open requests.
public struct SessionSnapshot: Sendable, Hashable, Identifiable {
    public var metadata: SessionMetadata
    public var status: SessionStatus
    public var pendingRequests: [PendingRequest]
    public var usedFallbackShell: Bool
    /// True while a process of the session runs or is being started. Stored by `SessionStore`, not derived from
    /// `status`: a live process can report `needsYou(error)`, and a failed launch has no process.
    public var hasLiveProcess: Bool
    /// True once the session log reached its size limit (S6). Records are still shown, but not saved any more.
    public var logFull: Bool

    public init(metadata: SessionMetadata, status: SessionStatus, pendingRequests: [PendingRequest],
                usedFallbackShell: Bool, hasLiveProcess: Bool, logFull: Bool = false) {
        self.metadata = metadata
        self.status = status
        self.pendingRequests = pendingRequests
        self.usedFallbackShell = usedFallbackShell
        self.hasLiveProcess = hasLiveProcess
        self.logFull = logFull
    }

    public var id: SessionID { metadata.id }

    /// True for `starting` (the first prompt is accepted before the CLI reports anything), `idle`, `needsYou(turnEnded)`,
    /// and for `stopped`, `needsYou(crashed)` and `needsYou(error)` when a CLI id is known (`cliSessionId` or
    /// `pendingCliSessionId`). Always false while a request is pending. The UI shows "Bereit" for `starting`.
    public var canSend: Bool {
        guard pendingRequests.isEmpty else { return false }
        switch status {
        case .starting, .idle, .needsYou(.turnEnded):
            return true
        case .stopped, .needsYou(.crashed), .needsYou(.error):
            return metadata.cliSessionId != nil || metadata.pendingCliSessionId != nil
        case .running, .stopping, .needsYou(.permission), .needsYou(.question):
            return false
        }
    }

}

/// A change published by `SessionStore`. `sequence` counts the records of one session in this store instance,
/// starting at 1, so that a loaded transcript can drop records it already contains.
public enum SessionUpdate: Sendable, Hashable {
    case snapshot(SessionSnapshot)
    case record(SessionID, sequence: Int, AgentEventRecord)
    /// The session was deleted (`SessionStore.delete`). Its files are gone and it is not restored.
    case removed(SessionID)
    /// The newest rate limit of any session (S8). Not logged; it is memory only.
    case usage(UsageState)
}

/// The log of a session as read from disk, with the sequence of the store at that moment.
public struct LoadedTranscript: Sendable, Hashable {
    public var contents: SessionLogContents
    public var sequence: Int

    public init(contents: SessionLogContents, sequence: Int) {
        self.contents = contents
        self.sequence = sequence
    }
}

/// The sessions of one project. The project is identified by its canonical path (D10).
public struct ProjectGroup: Sendable, Hashable, Identifiable {
    public let project: Project
    /// Newest first.
    public let sessions: [SessionSnapshot]

    public init(project: Project, sessions: [SessionSnapshot]) {
        self.project = project
        self.sessions = sessions
    }

    public var id: String { project.id }

    /// Groups by canonical project path, so `/tmp/x` and `/private/tmp/x` are one group. Groups are sorted by
    /// folder name, then path. Sessions are sorted newest first.
    public static func group(_ sessions: [SessionSnapshot]) -> [ProjectGroup] {
        let byProject = Dictionary(grouping: sessions) { $0.metadata.project }
        return byProject
            .map { project, members in
                ProjectGroup(
                    project: project,
                    sessions: members.sorted { $0.metadata.createdAt > $1.metadata.createdAt }
                )
            }
            .sorted { lhs, rhs in
                (lhs.project.displayName, lhs.project.path) < (rhs.project.displayName, rhs.project.path)
            }
    }
}

