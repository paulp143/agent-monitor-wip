import AgentMonitorCore
import SwiftUI

/// Renders a Markdown text block by block. Inline syntax comes from `AttributedString`. Links open only for
/// `http` and `https`.
struct MarkdownView: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(MarkdownBlock.parse(markdown).enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block)
            }
        }
        .textSelection(.enabled)
    }

    /// Inline Markdown with links limited to web addresses.
    static func inline(_ text: String) -> AttributedString {
        // Plain text is the fallback for a text that does not parse as inline Markdown.
        var result = (try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
        let blocked = result.runs.filter { run in
            guard let link = run.link else { return false }
            return !["http", "https"].contains(link.scheme?.lowercased() ?? "")
        }.map(\.range)
        for range in blocked {
            result[range].link = nil
        }
        return result
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Text(MarkdownView.inline(text))
                .font(level <= 2 ? .title3.bold() : .headline)
        case .paragraph(let text):
            Text(MarkdownView.inline(text))
        case .listItem(_, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("•")
                Text(MarkdownView.inline(text))
            }
        case .code(let language, let text):
            VStack(alignment: .leading, spacing: 4) {
                if let language {
                    Text(language)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ScrollView(.horizontal) {
                    Text(text)
                        .font(.system(.body, design: .monospaced))
                        .padding(8)
                }
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }
        case .quote(let text):
            Text(MarkdownView.inline(text))
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(.secondary)
                        .frame(width: 3)
                }
        case .rule:
            Divider()
        }
    }
}
