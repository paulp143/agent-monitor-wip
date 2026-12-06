import Foundation

/// A project skill that passed the checks (S8 plan §4). The app expands it itself; the CLI never loads it.
public struct Skill: Sendable, Equatable {
    public let name: String
    public let description: String?
    public let argumentHint: String?
    /// The text after the frontmatter. `$ARGUMENTS` is replaced by `SkillExpander`.
    public let body: String
    /// The bytes of `SKILL.md` as read. The trust digest covers them (`ProjectTrust`).
    public let skillFile: Data
}

/// Why a skill is refused. Refused, never stripped: a stripped field would change what the author relied on.
public enum SkillRefusal: Error, Sendable, Equatable {
    /// A key that grants tools, runs code or changes the model (`allowed-tools`, `hooks`, `model`, `mcp*`, …).
    case forbiddenKey(String)
    /// A key that is not in the allowed set.
    case unknownKey(String)
    /// Not the `key: value` subset: no frontmatter, a continuation line, a duplicate key or a malformed line.
    case badFrontmatter
    case missingName
    /// The folder name or the `name` value is not `[a-z0-9-]{1,64}`.
    case invalidName
    /// The `name` value differs from the folder name.
    case nameMismatch
    /// The file could not be read as a project file (outside the project, too large, not UTF-8, …).
    case file(ProjectFileRefusal)
}

/// One folder of `.sylvr/skills/` with its outcome.
public enum SkillStatus: Sendable, Equatable {
    case ready(Skill)
    case refused(name: String, SkillRefusal)
}

/// Finds and checks the skills of a project (S8 plan §4). Fail closed: any doubt refuses the skill.
public enum SkillParser {
    /// Largest `SKILL.md` in bytes (50 KB).
    public static let fileLimit = 50 * 1024
    static let allowedKeys: Set<String> = ["name", "description", "argument-hint", "license", "version"]
    static let forbiddenKeys: Set<String> = ["allowed-tools", "allowedTools", "hooks", "permissions", "model", "context", "agent"]

    /// Checks the bytes of a `SKILL.md` in the folder `folderName`.
    public static func parse(folderName: String, skillFile: Data) -> Result<Skill, SkillRefusal> {
        guard isValidName(folderName) else { return .failure(.invalidName) }
        guard skillFile.count <= fileLimit else { return .failure(.file(.tooLarge)) }
        guard let text = String(data: skillFile, encoding: .utf8) else { return .failure(.file(.notUTF8)) }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            line.hasSuffix("\r") ? String(line.dropLast()) : String(line)
        }
        guard lines.first == "---", let closing = lines.dropFirst().firstIndex(of: "---") else {
            return .failure(.badFrontmatter)
        }
        var fields: [String: String] = [:]
        for line in lines[1..<closing] {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            // An indented line continues the value above it: a multi-line value is not in the subset.
            if line.hasPrefix(" ") || line.hasPrefix("\t") { return .failure(.badFrontmatter) }
            guard let colon = line.firstIndex(of: ":") else { return .failure(.badFrontmatter) }
            let key = String(line[..<colon])
            guard isWellFormedKey(key) else { return .failure(.badFrontmatter) }
            if forbiddenKeys.contains(key) || key.hasPrefix("mcp") {
                return .failure(.forbiddenKey(key))
            }
            guard allowedKeys.contains(key) else { return .failure(.unknownKey(key)) }
            guard fields[key] == nil else { return .failure(.badFrontmatter) }
            fields[key] = unquoted(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        guard let name = fields["name"] else { return .failure(.missingName) }
        guard isValidName(name) else { return .failure(.invalidName) }
        guard name == folderName else { return .failure(.nameMismatch) }
        let body = lines[(closing + 1)...].joined(separator: "\n")
        return .success(Skill(
            name: name,
            description: fields["description"],
            argumentHint: fields["argument-hint"],
            body: body,
            skillFile: skillFile
        ))
    }

    /// Reads `.sylvr/skills/<name>/SKILL.md` through `ProjectFileReader` (D10: no symlink escape).
    public static func load(_ name: String, in project: Project) -> Result<Skill, SkillRefusal> {
        guard isValidName(name) else { return .failure(.invalidName) }
        switch ProjectFileReader.read(".sylvr/skills/\(name)/SKILL.md", in: project, limit: fileLimit) {
        case .success(let text):
            return parse(folderName: name, skillFile: Data(text.utf8))
        case .failure(let refusal):
            return .failure(.file(refusal))
        }
    }

    /// Every folder of `.sylvr/skills/` in name order, with its outcome. Hidden entries are left out. A skills folder
    /// that resolves outside the project yields nothing.
    public static func discover(in project: Project) -> [SkillStatus] {
        let folder = project.path + "/.sylvr/skills"
        guard RealpathResolver().relativePath(folder, root: project.path) != nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else {
            return []
        }
        return names.filter { !$0.hasPrefix(".") }.sorted().map { name in
            switch load(name, in: project) {
            case .success(let skill): return .ready(skill)
            case .failure(let refusal): return .refused(name: name, refusal)
            }
        }
    }

    /// `[a-z0-9-]{1,64}`.
    static func isValidName(_ name: String) -> Bool {
        (1...64).contains(name.count) && name.allSatisfy { character in
            character.isASCII && (character.isLowercase || character.isNumber || character == "-")
        }
    }

    /// Letters, digits, `-` and `_`, not starting with whitespace (checked by the caller).
    private static func isWellFormedKey(_ key: String) -> Bool {
        !key.isEmpty && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// Removes one pair of matching double or single quotes around a value.
    private static func unquoted(_ value: String) -> String {
        guard value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" else {
            return value
        }
        return String(value.dropFirst().dropLast())
    }
}
