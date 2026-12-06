import AgentMonitorCore
import SwiftUI

/// Asks before the first use of new or changed project instructions (S8, Q3): the preview is the text that is sent.
struct TrustSheet: View {
    let project: Project
    let instructions: SessionInstructions
    let onUse: () -> Void
    let onWithout: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Dieses Projekt bringt eigene Anweisungen für Claude mit (Ordner .sylvr). Sie wurden neu angelegt oder geändert.")
                .font(.headline)
            Text(project.displayName).foregroundStyle(.secondary)
            ScrollView {
                Text(instructions.text)
                    .font(.system(.body, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(minHeight: 240)
            .padding(8)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("Abbrechen", role: .cancel, action: onCancel)
                Spacer()
                Button("Ohne Anweisungen starten", action: onWithout)
                Button("Verwenden", action: onUse)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 560)
    }
}
