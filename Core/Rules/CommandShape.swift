import Foundation

/// Shape checks of a Bash command for the auto rules (D7, S7 plan §4).
public enum CommandShape {
    /// Characters that make a command compound: pipes, lists, subshells, command substitution, redirections, variable
    /// expansion, backslash escapes, and line breaks. Quotes are not parsed, so a quoted occurrence counts too.
    private static let compoundCharacters: Set<Character> = ["|", "&", ";", "<", ">", "(", ")", "$", "`", "\\", "\n", "\r"]

    /// True if the command contains any compound character. A compound command never matches an allow rule, because
    /// the app does not parse shell syntax: refusing without a parser leaves no gap between our reading and the shell's.
    public static func isCompound(_ command: String) -> Bool {
        command.contains(where: compoundCharacters.contains)
    }
}
