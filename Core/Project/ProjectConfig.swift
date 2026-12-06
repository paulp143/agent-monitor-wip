import Foundation

/// What the project's `.sylvr` folder contributes to a session (S8 plan §3, §4). Read by Core, never by the CLI.
public struct ProjectConfig: Sendable, Equatable {
    /// Largest `.sylvr/instructions.md` in bytes (50 KB).
    public static let instructionsLimit = 50 * 1024
    /// Bytes of all context files together (200 KB), counted in list order.
    public static let contextBudget = 200 * 1024
    /// Largest `.sylvr/context.json` in bytes.
    static let contextListLimit = 64 * 1024
    /// The only accepted `formatVersion` of `context.json`.
    static let contextListVersion = 1

    /// The instructions text, or `nil` if the file is absent, refused, or only whitespace.
    public var instructions: String?
    /// The entries of `context.json` in list order, each with its status.
    public var contextFiles: [ContextFile]
    /// Problems with the folder, as reason codes. A problem never adds content.
    public var issues: [ProjectConfigIssue]
    /// The folders of `.sylvr/skills/` with their outcome (S8 §4).
    public var skills: [SkillStatus]

    public init(instructions: String?, contextFiles: [ContextFile], issues: [ProjectConfigIssue], skills: [SkillStatus] = []) {
        self.instructions = instructions
        self.contextFiles = contextFiles
        self.issues = issues
        self.skills = skills
    }

    /// Bytes of the context files that are passed on.
    public var includedByteCount: Int {
        contextFiles.reduce(0) { total, file in
            if case .included(let text) = file.status { return total + text.utf8.count }
            return total
        }
    }

    /// Reads the project's instructions and context files.
    ///
    /// Every context entry is checked against the draft blocklist's Read paths and the user's list (both always apply),
    /// then read through `ProjectFileReader`. Files are taken in list order until the budget is used; a file that does
    /// not fit the rest is skipped whole.
    public static func load(_ project: Project, blocklist: Blocklist) -> ProjectConfig {
        let skills = SkillParser.discover(in: project)
        var issues: [ProjectConfigIssue] = []
        var instructions: String?
        switch ProjectFileReader.read(".sylvr/instructions.md", in: project, limit: instructionsLimit) {
        case .success(let text):
            instructions = text.allSatisfy(\.isWhitespace) ? nil : text
        case .failure(.notFound):
            break
        case .failure(let refusal):
            issues.append(.instructionsRefused(refusal))
        }

        let entries: [String]
        switch ProjectFileReader.read(".sylvr/context.json", in: project, limit: contextListLimit) {
        case .success(let json):
            guard let list = decodeContextList(json) else {
                return ProjectConfig(instructions: instructions, contextFiles: [], issues: issues + [.contextListCorrupt], skills: skills)
            }
            entries = list
        case .failure(.notFound):
            entries = []
        case .failure(let refusal):
            return ProjectConfig(instructions: instructions, contextFiles: [], issues: issues + [.contextListRefused(refusal)], skills: skills)
        }

        var remaining = contextBudget
        let contextFiles = entries.map { relative -> ContextFile in
            if isBlocked(relative, project: project, blocklist: blocklist) {
                return ContextFile(path: relative, status: .skipped(.refused(.blocked)))
            }
            switch ProjectFileReader.read(relative, in: project, limit: contextBudget) {
            case .success(let text):
                guard !text.contains(SystemPromptComposer.closingTag) else {
                    return ContextFile(path: relative, status: .skipped(.refused(.containsMarker)))
                }
                let size = text.utf8.count
                guard size <= remaining else {
                    return ContextFile(path: relative, status: .skipped(.overBudget))
                }
                remaining -= size
                return ContextFile(path: relative, status: .included(text: text))
            case .failure(let refusal):
                return ContextFile(path: relative, status: .skipped(.refused(refusal)))
            }
        }
        return ProjectConfig(instructions: instructions, contextFiles: contextFiles, issues: issues, skills: skills)
    }

    /// The `files` of a `context.json` with the accepted version, or `nil` if the document is not usable.
    static func decodeContextList(_ json: String) -> [String]? {
        struct ContextList: Decodable {
            let formatVersion: Int
            let files: [String]
        }
        guard let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode(ContextList.self, from: data),
              list.formatVersion == contextListVersion else {
            return nil
        }
        return list.files
    }

    /// True if a Read path of the draft or the user's list matches the entry, as written or as resolved (D10).
    static func isBlocked(_ relative: String, project: Project, blocklist: Blocklist) -> Bool {
        let patterns = (Blocklist.draft.entries + blocklist.entries)
            .filter { $0.toolName == "Read" }
            .compactMap(\.pattern)
        var candidates = [relative]
        if let canonical = RealpathResolver().relativePath(project.path + "/" + relative, root: project.path) {
            candidates.append(canonical)
        }
        return candidates.contains { candidate in
            patterns.contains { Blocklist.pathMatches($0, relativePath: candidate) }
        }
    }
}

/// One entry of `context.json` with its outcome.
public struct ContextFile: Sendable, Equatable {
    public let path: String
    public let status: ContextFileStatus

    public init(path: String, status: ContextFileStatus) {
        self.path = path
        self.status = status
    }
}

/// Whether a context file is passed on.
public enum ContextFileStatus: Sendable, Equatable {
    case included(text: String)
    case skipped(ContextSkipReason)
}

/// Why a context file is not passed on. Codes only.
public enum ContextSkipReason: Sendable, Equatable {
    /// Did not fit the rest of the budget; the file is left out whole, never cut.
    case overBudget
    /// Refused by the reader or the blocklist.
    case refused(ProjectFileRefusal)
}

/// A problem with the project's `.sylvr` folder. Codes only.
public enum ProjectConfigIssue: Sendable, Equatable {
    case instructionsRefused(ProjectFileRefusal)
    case contextListRefused(ProjectFileRefusal)
    /// `context.json` is not valid JSON, lacks the list, or has another `formatVersion`.
    case contextListCorrupt
}
