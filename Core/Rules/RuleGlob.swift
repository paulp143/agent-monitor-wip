import Foundation

/// The glob of an auto rule (D7, S7 plan §4). Only literal characters, `*` and `**` have a meaning. `?`, brackets,
/// braces, `~` and `$` are literal; there is no escaping and no expansion.
public struct RuleGlob: Sendable, Hashable {
    public enum Mode: Sendable, Hashable {
        /// A path relative to the project root. `*` stays within one component; `**` as a whole component matches
        /// zero or more components. The match is case-insensitive (APFS).
        case path
        /// A command line. `*` matches a run of characters from `RuleGlob.commandWildcardCharacters` only; `**` equals
        /// `*`. A `*` never consumes a character of a word that is a path escape (an absolute path, a `~` path, or a
        /// word with `..`; see `CommandWords`). Literal pattern characters are not checked (B1). The match is
        /// case-sensitive.
        case command
    }

    /// The pattern as stored (a command pattern without surrounding spaces).
    public let pattern: String
    public let mode: Mode

    /// Characters a `*` matches in command mode. Quotes, `=`, `~`, `!`, `*`, `?`, brackets and braces are not among them,
    /// so a wildcard cannot reach into a quoted or assigned part of a command.
    public static let commandWildcardCharacters: Set<Character> = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ._/:@%+,-"
    )

    /// nil if the pattern is empty, a path pattern starts with `/` or has a `..` component, or the first word of a
    /// command pattern contains `*`.
    public init?(pattern: String, mode: Mode) {
        switch mode {
        case .path:
            guard !pattern.isEmpty, !pattern.hasPrefix("/") else { return nil }
            guard !pattern.split(separator: "/", omittingEmptySubsequences: false).contains("..") else { return nil }
            self.pattern = pattern
        case .command:
            let trimmed = pattern.trimmingCharacters(in: .whitespaces)
            guard let firstWord = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
            guard !firstWord.contains("*") else { return nil }
            self.pattern = trimmed
        }
        self.mode = mode
    }

    /// Whether `text` matches the whole pattern. Command mode expects the trimmed command; the caller trims it.
    public func matches(_ text: String) -> Bool {
        switch mode {
        case .path:
            let patternParts = pattern.lowercased().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let textParts = text.lowercased().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            return Self.matchComponents(patternParts[...], textParts[...])
        case .command:
            let tokens = Self.tokens(pattern)
            let characters = Array(text)
            let escape = CommandWords.escapeMask(characters)
            return Self.matchCharacters(tokens[...], characters[...]) { index in
                Self.commandWildcardCharacters.contains(characters[index]) && !escape[index]
            }
        }
    }

    // MARK: - Matching

    /// One pattern element: a literal character or a wildcard run.
    private enum Token: Equatable {
        case literal(Character)
        case star
    }

    /// Consecutive `*` collapse into one wildcard, so `**` equals `*` in a segment or a command.
    private static func tokens(_ text: String) -> [Token] {
        var result: [Token] = []
        for character in text {
            if character == "*" {
                if result.last != .star { result.append(.star) }
            } else {
                result.append(.literal(character))
            }
        }
        return result
    }

    private static func matchComponents(_ pattern: ArraySlice<String>, _ text: ArraySlice<String>) -> Bool {
        guard let first = pattern.first else { return text.isEmpty }
        if first == "**" {
            // Zero or more whole components.
            for skip in 0...text.count where matchComponents(pattern.dropFirst(), text.dropFirst(skip)) {
                return true
            }
            return false
        }
        guard let component = text.first, matchCharacters(tokens(first)[...], Array(component)[...], allowed: { _ in true }) else {
            return false
        }
        return matchComponents(pattern.dropFirst(), text.dropFirst())
    }

    /// Matches tokens against characters. A wildcard consumes the character at an index that `allowed` accepts. The
    /// indices are those of the array the slice comes from.
    private static func matchCharacters(
        _ pattern: ArraySlice<Token>,
        _ text: ArraySlice<Character>,
        allowed: (Int) -> Bool
    ) -> Bool {
        guard let first = pattern.first else { return text.isEmpty }
        switch first {
        case .literal(let expected):
            guard let actual = text.first, actual == expected else { return false }
            return matchCharacters(pattern.dropFirst(), text.dropFirst(), allowed: allowed)
        case .star:
            var rest = text
            while true {
                if matchCharacters(pattern.dropFirst(), rest, allowed: allowed) {
                    return true
                }
                guard !rest.isEmpty, allowed(rest.startIndex) else { return false }
                rest = rest.dropFirst()
            }
        }
    }
}
