import Foundation

/// Stable identity of a session: a UUID, stored as a lowercase string.
public struct SessionID: Sendable, Hashable, Codable, CustomStringConvertible {
    public let uuid: UUID

    public init(uuid: UUID = UUID()) {
        self.uuid = uuid
    }

    public var description: String { uuid.uuidString.lowercased() }

    /// Stored as the single string `description`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let uuid = UUID(uuidString: text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a UUID")
        }
        self.uuid = uuid
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// Persisted metadata of one session (D6), stored as `<id>.json` next to its JSONL log.
public struct SessionMetadata: Sendable, Hashable, Codable, Identifiable {
    public static let currentFormatVersion = 1

    public var formatVersion: Int
    public let id: SessionID
    public var name: String
    /// The project path is stored as it is and not normalized again (D10).
    public let project: Project
    public let agentKind: AgentKind
    public var cliSessionId: String?
    public var status: SessionStatus
    public let createdAt: Date
    public var updatedAt: Date

    /// `name` defaults to the project's display name, `updatedAt` to `createdAt`.
    public init(id: SessionID = SessionID(), name: String? = nil, project: Project, agentKind: AgentKind,
                cliSessionId: String? = nil, status: SessionStatus = .starting, createdAt: Date, updatedAt: Date? = nil) {
        self.formatVersion = Self.currentFormatVersion
        self.id = id
        self.name = name ?? project.displayName
        self.project = project
        self.agentKind = agentKind
        self.cliSessionId = cliSessionId
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// Copies the status and, if it is not nil, the CLI session id from the reducer, and sets `updatedAt`.
    public mutating func update(from state: SessionState, at date: Date) {
        status = state.status
        if let sessionId = state.cliSessionId {
            cliSessionId = sessionId
        }
        updatedAt = date
    }

    /// Stable keys (D6). Evolution rule: new fields only as optionals, renames keep the old key via CodingKeys.
    private enum CodingKeys: String, CodingKey {
        case formatVersion, id, name, project, agentKind, cliSessionId, status, createdAt, updatedAt
    }
}
