import Foundation

/// Expands `/name arguments` into the prompt of a passing skill (S8 plan §4). Sylvr does it, not the CLI: the CLI loads
/// no skills (`--disable-slash-commands`), so no `allowed-tools` or preprocessing of the skill can apply.
public enum SkillExpander {
    /// The prompt to send and the label of the message, or `nil` if `text` does not name a passing skill. A `nil` text
    /// is sent unchanged.
    ///
    /// The prompt is a fixed preface, then the body of the skill with `$ARGUMENTS` replaced by the arguments. Nothing
    /// else is added or run: `!` followed by a backtick stays plain text. The arguments are the rest of the message
    /// after the name, trimmed, so a multi-line message is not cut.
    public static func expand(_ text: String, skills: [Skill]) -> (prompt: String, use: SkillUse)? {
        guard text.hasPrefix("/") else { return nil }
        let afterSlash = text.dropFirst()
        let nameEnd = afterSlash.firstIndex(where: \.isWhitespace) ?? afterSlash.endIndex
        let name = String(afterSlash[..<nameEnd])
        guard let skill = skills.first(where: { $0.name == name }) else { return nil }
        let arguments = String(afterSlash[nameEnd...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let body = skill.body
            .trimmingCharacters(in: .newlines)
            .replacingOccurrences(of: "$ARGUMENTS", with: arguments)
        let prompt = "Skill \"\(name)\" (from .sylvr/skills/\(name)/SKILL.md):\n\n\(body)"
        return (prompt, SkillUse(name: name, arguments: arguments))
    }
}
