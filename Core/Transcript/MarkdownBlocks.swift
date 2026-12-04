import Foundation

/// A block of a Markdown text. Block level only: tables and images show as text. Inline syntax (emphasis, links,
/// code spans) is left in the text for the App to render with `AttributedString(markdown:)`.
public enum MarkdownBlock: Sendable, Hashable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case listItem(ordered: Bool, text: String)
    case code(language: String?, text: String)
    case quote(String)
    case rule

    /// Splits `text` into blocks. A fenced code block runs to its closing fence, or to the end of the text.
    public static func parse(_ text: String) -> [MarkdownBlock] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var quote: [String] = []

        func flushText() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph = []
            }
            if !quote.isEmpty {
                blocks.append(.quote(quote.joined(separator: "\n")))
                quote = []
            }
        }

        var index = 0
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            index += 1

            if trimmed.hasPrefix("```") {
                flushText()
                let language = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                index += 1 // the closing fence, or past the end
                blocks.append(.code(language: language.isEmpty ? nil : language, text: code.joined(separator: "\n")))
            } else if trimmed.isEmpty {
                flushText()
            } else if trimmed.hasPrefix(">") {
                if !paragraph.isEmpty {
                    blocks.append(.paragraph(paragraph.joined(separator: "\n")))
                    paragraph = []
                }
                quote.append(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))
            } else if let heading = heading(trimmed) {
                flushText()
                blocks.append(heading)
            } else if isRule(trimmed) {
                flushText()
                blocks.append(.rule)
            } else if let item = listItem(trimmed) {
                flushText()
                blocks.append(item)
            } else {
                if !quote.isEmpty {
                    blocks.append(.quote(quote.joined(separator: "\n")))
                    quote = []
                }
                paragraph.append(trimmed)
            }
        }
        flushText()
        return blocks
    }

    /// `#` to `######` followed by a space.
    private static func heading(_ line: String) -> MarkdownBlock? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level) else { return nil }
        let rest = line.dropFirst(level)
        guard rest.first == " " else { return nil }
        return .heading(level: level, text: rest.trimmingCharacters(in: .whitespaces))
    }

    /// Three or more `-`, `*` or `_`, with nothing else.
    private static func isRule(_ line: String) -> Bool {
        guard let marker = line.first, "-*_".contains(marker) else { return false }
        return line.count >= 3 && line.allSatisfy { $0 == marker }
    }

    /// `- item`, `* item`, `+ item`, or `1. item`.
    private static func listItem(_ line: String) -> MarkdownBlock? {
        for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) {
            return .listItem(ordered: false, text: line.dropFirst(2).trimmingCharacters(in: .whitespaces))
        }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") else { return nil }
        return .listItem(ordered: true, text: rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
    }
}
