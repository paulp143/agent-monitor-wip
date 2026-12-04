import AgentMonitorCore
import SwiftUI

/// The message field. Sending is enabled only while `canSend` holds (no turn running, no open request).
struct ComposerView: View {
    @Bindable var model: AppModel
    let snapshot: SessionSnapshot
    @State private var draft = ""

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Nachricht an Claude", text: $draft, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...6)
                .disabled(!snapshot.canSend)
                .onSubmit(send)
            Button("Senden", action: send)
                .disabled(!snapshot.canSend || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding()
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard snapshot.canSend, !text.isEmpty else { return }
        model.send(text, to: snapshot.id)
        draft = ""
    }
}
