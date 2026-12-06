import SwiftUI

/// An agent message of more than `collapseThreshold` lines. It starts collapsed to its first line, like the thinking
/// block (Q6), so the chat stays readable and the whole text is one click away. Short messages stay open.
struct LongAgentText: View {
    let markdown: String
    @State private var expanded = false

    /// Messages with more lines than this start collapsed. A proposed default, to confirm at the stop point.
    static let collapseThreshold = 12

    static func isLong(_ markdown: String) -> Bool {
        markdown.split(separator: "\n", omittingEmptySubsequences: false).count > collapseThreshold
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            MarkdownView(markdown: markdown)
                .padding(.top, 4)
        } label: {
            Text(preview)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// The first line with text, at most 120 characters.
    private var preview: String {
        let first = markdown.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        return String(first.prefix(120))
    }
}
