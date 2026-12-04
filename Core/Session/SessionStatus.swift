import Foundation

/// Why the user is needed (D3).
public enum NeedsYouReason: String, Sendable, Hashable, Codable, CaseIterable {
    case permission, question, turnEnded, crashed, error
}

/// The status shown in the session list.
public enum SessionStatus: Sendable, Hashable {
    /// Process launched, nothing from the user or the agent yet.
    case starting
    /// A turn is in progress.
    case running
    /// Alive and waiting for input; the user has acknowledged.
    case idle
    /// The app requested a stop; the stop chain is in progress.
    case stopping
    /// No process. Resumable through the CLI session id (D5, "paused").
    case stopped
    case needsYou(NeedsYouReason)

    public var needsYouReason: NeedsYouReason? {
        if case .needsYou(let reason) = self { return reason }
        return nil
    }
}

/// `{"state":"starting"|"running"|"idle"|"stopping"|"stopped"}` or `{"state":"needsYou","reason":"<reason>"}`.
/// An unknown state or reason decodes to `.stopped`, so newer metadata never hides a session.
extension SessionStatus: Codable {
    private enum CodingKeys: String, CodingKey {
        case state, reason
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try? container.decode(String.self, forKey: .state) {
        case "starting": self = .starting
        case "running": self = .running
        case "idle": self = .idle
        case "stopping": self = .stopping
        case "needsYou":
            if let reason = try? container.decode(NeedsYouReason.self, forKey: .reason) {
                self = .needsYou(reason)
            } else {
                self = .stopped
            }
        default: self = .stopped
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .starting: try container.encode("starting", forKey: .state)
        case .running: try container.encode("running", forKey: .state)
        case .idle: try container.encode("idle", forKey: .state)
        case .stopping: try container.encode("stopping", forKey: .state)
        case .stopped: try container.encode("stopped", forKey: .state)
        case .needsYou(let reason):
            try container.encode("needsYou", forKey: .state)
            try container.encode(reason, forKey: .reason)
        }
    }
}
