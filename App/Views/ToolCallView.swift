import AgentMonitorCore
import SwiftUI

/// A tool call with its input and result, collapsed by default. Bash commands and edits are shown prominently.
struct ToolCallView: View {
    let call: ToolCall
    let result: ToolResult?

    var body: some View {
        DisclosureGroup("Werkzeug: \(call.name)") {
            VStack(alignment: .leading, spacing: 8) {
                if let command = call.input.objectValue?["command"]?.stringValue {
                    codeBlock(command)
                }
                ForEach(Array(call.edits.enumerated()), id: \.offset) { _, edit in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(edit.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        ForEach(Array(edit.replacements.enumerated()), id: \.offset) { _, replacement in
                            DiffView(lines: LineDiff.lines(old: replacement.oldText, new: replacement.newText))
                        }
                    }
                }
                Text("Eingabe")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                codeBlock(Self.pretty(call.input))
                if let result {
                    Text(result.isError ? "Fehler" : "Ergebnis")
                        .font(.caption)
                        .foregroundStyle(result.isError ? .red : .secondary)
                    codeBlock(result.content.stringValue ?? Self.pretty(result.content))
                }
            }
            .padding(.top, 4)
        }
    }

    private func codeBlock(_ text: String) -> some View {
        ScrollView(.horizontal) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
        }
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    /// The JSON value as indented text. The compact form is the fallback if it cannot be indented.
    static func pretty(_ value: JSONValue) -> String {
        guard let data = try? value.serialized() else { return "" }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let indented = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed])
        else {
            return String(decoding: data, as: UTF8.self)
        }
        return String(decoding: indented, as: UTF8.self)
    }
}
