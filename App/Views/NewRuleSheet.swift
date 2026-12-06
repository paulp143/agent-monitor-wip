import AgentMonitorCore
import SwiftUI

/// Creates an allow rule in Settings, without a pending request (S7). Nothing is answered by this sheet; a rule only
/// applies to later requests, and the blocklist still wins.
struct NewRuleSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var toolName = "Bash"
    @State private var pattern = ""
    /// nil means "Alle Claude-Sessions", otherwise the project the rule applies to.
    @State private var project: Project?
    @State private var errorMessage: String?

    private static let toolNames = ["Bash", "Read", "Edit", "Task", "TodoWrite", "BashOutput"]

    private var usesPattern: Bool { RuleText.patternToolNames.contains(toolName) }
    private var trimmedPattern: String { pattern.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var glob: RuleGlob? {
        switch toolName {
        case "Bash": RuleGlob(pattern: trimmedPattern, mode: .command)
        case "Read", "Edit": RuleGlob(pattern: trimmedPattern, mode: .path)
        default: nil
        }
    }

    private var compound: Bool {
        toolName == "Bash" && CommandShape.isCompound(trimmedPattern)
    }

    private var canSave: Bool {
        if !usesPattern { return true }
        return !trimmedPattern.isEmpty && glob != nil && !compound
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Regel hinzufügen")
                .font(.headline)
            Picker("Werkzeug", selection: $toolName) {
                ForEach(Self.toolNames, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            if usesPattern {
                TextField(toolName == "Bash" ? "Befehlsmuster, z. B. git status" : "Pfadmuster, relativ zum Projekt, z. B. src/**",
                          text: $pattern)
                    .font(.system(.body, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
            }
            Picker("Gilt für", selection: $project) {
                Text("Alle Claude-Sessions").tag(Project?.none)
                ForEach(model.groups.map(\.project), id: \.self) { project in
                    Text(RuleText.scopeTitle(projectName: project.displayName)).tag(Project?.some(project))
                }
            }
            checkLines
            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Abbrechen") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Speichern") {
                    save()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    @ViewBuilder
    private var checkLines: some View {
        if compound {
            Text("Befehle mit |, &&, ;, Umleitungen oder $ werden nie automatisch erlaubt.")
                .foregroundStyle(.orange)
        } else if usesPattern && glob == nil && !trimmedPattern.isEmpty {
            Text("Das Muster ist ungültig. Pfade müssen relativ zum Projekt sein und dürfen kein .. enthalten.")
                .foregroundStyle(.orange)
        }
    }

    private func save() {
        let scope: RuleScope = project.map { .project($0) } ?? .agentKind(.claude)
        do {
            try model.saveRule(toolName: toolName, pattern: usesPattern ? trimmedPattern : nil, scope: scope)
        } catch {
            errorMessage = error.message
            return
        }
        dismiss()
    }
}
