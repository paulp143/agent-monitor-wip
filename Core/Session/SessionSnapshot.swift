import Foundation

/// The state of one session as the UI shows it: persisted metadata plus the derived status and open requests.
public struct SessionSnapshot: Sendable, Hashable, Identifiable {
    public var metadata: SessionMetadata
    public var status: SessionStatus
    public var pendingRequests: [PendingRequest]
    public var usedFallbackShell: Bool

    public init(metadata: SessionMetadata, status: SessionStatus, pendingRequests: [PendingRequest], usedFallbackShell: Bool) {
        self.metadata = metadata
        self.status = status
        self.pendingRequests = pendingRequests
        self.usedFallbackShell = usedFallbackShell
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

    /// True while a process of the session runs or is being started or stopped. Derived from `status`: `stopped` and
    /// `needsYou(crashed)` have no process. `needsYou(error)` is not counted as live: a failed launch has no process,
    /// and the status does not tell it apart from an error reported by a running process.
    public var hasLiveProcess: Bool {
        switch status {
        case .starting, .running, .stopping, .idle, .needsYou(.turnEnded), .needsYou(.permission), .needsYou(.question):
            return true
        case .stopped, .needsYou(.crashed), .needsYou(.error):
            return false
        }
    }
}

/// A change published by `SessionStore`. `sequence` counts the records of one session in this store instance,
/// starting at 1, so that a loaded transcript can drop records it already contains.
public enum SessionUpdate: Sendable, Hashable {
    case snapshot(SessionSnapshot)
    case record(SessionID, sequence: Int, AgentEventRecord)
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

