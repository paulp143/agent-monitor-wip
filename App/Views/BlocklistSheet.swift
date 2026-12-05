import AgentMonitorCore
import SwiftUI

/// The blocklist draft, shown before the first rule is saved and in Settings. Rules apply only after the user confirms.
struct BlocklistSheet: View {
    let model: AppModel
    /// Called after a confirmation, so that the rule sheet can follow.
    var onConfirmed: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sperrliste bestätigen")
                .font(.headline)
            Text("Diese Befehle und Pfade fragen immer, auch wenn eine Regel passt.")
            List(Blocklist.draft.entries, id: \.self) { entry in
                Text(RuleText.blocklistEntry(entry))
                    .font(.system(.body, design: .monospaced))
            }
            .frame(minHeight: 260)
            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Später") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Bestätigen") {
                    confirm()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func confirm() {
        do {
            try model.confirmBlocklist()
            dismiss()
            onConfirmed()
        } catch {
            errorMessage = error.message
        }
    }
}
