import AgentMonitorCore
import SwiftUI

/// A line diff: removed lines in red, added lines in green, both monospaced.
struct DiffView: View {
    let lines: [DiffLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                let style = Self.style(of: line)
                Text(style.prefix + style.text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(style.color)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(style.background)
            }
        }
        .textSelection(.enabled)
        .padding(6)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    private static func style(of line: DiffLine) -> (prefix: String, text: String, color: Color, background: Color) {
        switch line {
        case .same(let text): ("  ", text, .secondary, .clear)
        case .removed(let text): ("- ", text, .red, .red.opacity(0.12))
        case .added(let text): ("+ ", text, .green, .green.opacity(0.12))
        }
    }
}
