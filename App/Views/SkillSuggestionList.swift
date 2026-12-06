import AgentMonitorCore
import SwiftUI

/// The skills that match a `/` draft. A click inserts the command word.
struct SkillSuggestionList: View {
    let skills: [Skill]
    let onPick: (Skill) -> Void

    var body: some View {
        if skills.isEmpty {
            Text("Kein passender Skill. Skills stehen unter .sylvr/skills und werden nach der Freigabe angeboten.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(skills, id: \.name) { skill in
                    Button {
                        onPick(skill)
                    } label: {
                        HStack {
                            Text("/\(skill.name)").fontWeight(.medium)
                            if let hint = skill.argumentHint {
                                Text(hint).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let description = skill.description {
                                Text(description).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
