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

    /// True if the word (quotes removed) contains `..`, or a path part starts with `/` or `~`.
    static func isPathEscape(_ word: String) -> Bool {
        let cleaned = word.filter { $0 != "'" && $0 != "\"" }
        if cleaned.contains("..") { return true }
        return pathParts(cleaned).contains { $0.hasPrefix("/") || $0.hasPrefix("~") }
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
