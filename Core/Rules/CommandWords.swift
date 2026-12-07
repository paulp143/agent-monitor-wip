import Foundation

/// Words of a Bash command as the rules see them (B1, B2). No shell parser: words are split on spaces and tabs, and
/// quotes are removed from each word. Compound commands never reach an allow rule (`CommandShape`), so this is enough.
enum CommandWords {
    static func isSeparator(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }

    /// The words of `command` with `'` and `"` removed; empty words are dropped. Case is kept.
    static func split(_ command: String) -> [String] {
        command.split(whereSeparator: isSeparator)
            .map { String($0.filter { $0 != "'" && $0 != "\"" }) }
            .filter { !$0.isEmpty }
    }

    /// The parts of a word that can be paths: split at `=`, `:` and `,`, empty parts dropped (`--file=/x`, `HEAD:../x`).
    static func pathParts(_ word: String) -> [Substring] {
        word.split(whereSeparator: { $0 == "=" || $0 == ":" || $0 == "," })
    }

    /// True if the word (quotes removed) contains `..`, or a path part starts with `/` or `~`, or after an option prefix
    /// (`-f/etc/x`, `-I/etc`, `--f/etc`) with at most one option letter. A relative path (`src/a.swift`) is not an escape.
    static func isPathEscape(_ word: String) -> Bool {
        let cleaned = word.filter { $0 != "'" && $0 != "\"" }
        if cleaned.contains("..") { return true }
        return pathParts(cleaned).contains { part in
            if part.hasPrefix("/") || part.hasPrefix("~") { return true }
            return isGluedOptionPath(part)
        }
    }

    /// True for a part that starts with one or more option dashes (or `+`, `@`, `%`), then at most one letter, then `/`
    /// or `~`: a path glued to a short option (`-f/etc/passwd`, `-I/etc`).
    private static func isGluedOptionPath(_ part: Substring) -> Bool {
        let optionMarks: Set<Character> = ["-", "+", "@", "%"]
        let marks = part.prefix(while: { optionMarks.contains($0) })
        guard !marks.isEmpty else { return false }
        var rest = part.dropFirst(marks.count)
        if let letter = rest.first, letter.isLetter {
            rest = rest.dropFirst()
        }
        return rest.hasPrefix("/") || rest.hasPrefix("~")
    }

    /// For each character of `text`: true if it belongs to a word that is a path escape. Separators are false.
    static func escapeMask(_ text: [Character]) -> [Bool] {
        var mask = Array(repeating: false, count: text.count)
        var start = 0
        while start < text.count {
            if isSeparator(text[start]) {
                start += 1
                continue
            }
            var end = start
            while end < text.count, !isSeparator(text[end]) { end += 1 }
            if isPathEscape(String(text[start..<end])) {
                for index in start..<end { mask[index] = true }
            }
            start = end
        }
        return mask
    }
}
