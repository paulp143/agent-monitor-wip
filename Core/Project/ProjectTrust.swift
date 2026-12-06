import CryptoKit
import Foundation

/// A passing skill as the trust digest sees it: its name and the bytes of its `SKILL.md` (S8 plan §3, §4).
public struct ProjectTrustSkill: Sendable, Hashable {
    public let name: String
    public let skillFile: Data

    public init(name: String, skillFile: Data) {
        self.name = name
        self.skillFile = skillFile
    }
}

/// Which `.sylvr` content the user has approved per project (S8 plan §3). Stored as digests, never as content.
///
/// The digest covers the composed prompt text and every passing skill, so a changed instruction, context file or
/// skill asks again before it is used (prompt injection from a cloned repository).
public struct ProjectTrust: Sendable, Codable, Equatable {
    /// Approved digest per canonical project path (D10).
    public private(set) var approved: [String: String]

    public init(approved: [String: String] = [:]) {
        self.approved = approved
    }

    public mutating func approve(_ digest: String, for project: Project) {
        approved[project.path] = digest
    }

    public func isTrusted(_ digest: String, for project: Project) -> Bool {
        approved[project.path] == digest
    }

    /// SHA-256 in lowercase hex over the composed text (or its absence) and each skill in name order.
    /// Each field is written with its byte length first, so no two different inputs give the same byte stream.
    public static func digest(composed: String?, skills: [ProjectTrustSkill]) -> String {
        var hasher = SHA256()
        func feed(_ bytes: Data) {
            hasher.update(data: Data("\(bytes.count):".utf8))
            hasher.update(data: bytes)
        }
        if let composed {
            feed(Data("text".utf8))
            feed(Data(composed.utf8))
        } else {
            feed(Data("no-text".utf8))
        }
        for skill in skills.sorted(by: { $0.name < $1.name }) {
            feed(Data("skill".utf8))
            feed(Data(skill.name.utf8))
            feed(skill.skillFile)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
