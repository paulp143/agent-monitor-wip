import SwiftUI

/// The thinking of the agent, collapsed by default. Claude sends empty text in stream-json, so an empty block says so.
struct ThinkingView: View {
    let text: String

    var body: some View {
        DisclosureGroup("Gedanken") {
            Text(text.isEmpty ? "Kein Text übermittelt." : text)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(.top, 4)
        }
        .foregroundStyle(.secondary)
    }
}
