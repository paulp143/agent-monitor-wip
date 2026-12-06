import AgentMonitorCore
import SwiftUI

/// The message field. Sending is enabled only while `canSend` holds (no turn running, no open request).
struct ComposerView: View {
    @Bindable var model: AppModel
    let snapshot: SessionSnapshot
    @State private var draft = ""
    /// The skills offered for a `/` draft. Read when the draft starts a command, not on every change elsewhere (S8).
    @State private var skills: [Skill] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if draft.hasPrefix("/") {
                SkillSuggestionList(skills: matching, onPick: pick)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Nachricht an Claude", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...6)
                    .disabled(!snapshot.canSend)
                    .onSubmit(send)
                Button("Senden", action: send)
                    .disabled(!snapshot.canSend || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
        .onChange(of: draft) { _, newValue in
            if newValue.hasPrefix("/") {
                skills = model.availableSkills(for: snapshot.metadata.project)
            }
        }
    }

    /// The skills whose `/name` starts with the typed command word.
    private var matching: [Skill] {
        let typed = draft.prefix { !$0.isWhitespace }
        return skills.filter { ("/" + $0.name).hasPrefix(typed) }
    }

    private func pick(_ skill: Skill) {
        draft = "/\(skill.name) "
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard snapshot.canSend, !text.isEmpty else { return }
        model.send(text, to: snapshot.id)
        draft = ""
    }
}
