import AgentMonitorCore
import SwiftUI

/// The Settings window (⌘,): the auto rules and the blocklist (S7).
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            RulesSettingsView(model: model)
                .tabItem { Label("Regeln", systemImage: "checkmark.shield") }
            BlocklistSettingsView(model: model)
                .tabItem { Label("Sperrliste", systemImage: "hand.raised") }
        }
        .frame(width: 680, height: 440)
    }
}

/// The rules: the switch, the table, and the deletion with confirmation.
struct RulesSettingsView: View {
    let model: AppModel
    @State private var pendingDelete: AutoRule?
    @State private var showingNewRule = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle("Automatische Regeln aktiv", isOn: Binding(
                    get: { model.rulesEnabled },
                    set: { model.setRulesEnabled($0) }
                ))
                Spacer()
                Button {
                    showingNewRule = true
                } label: {
                    Label("Regel hinzufügen…", systemImage: "plus")
                }
            }
            if case .unreadable = model.rulesState {
                Text("Die Regeldatei ist beschädigt. Automatische Regeln sind aus.")
                    .foregroundStyle(.red)
            }
            Table(model.autoRules) {
                TableColumn("Werkzeug") { rule in
                    Text(rule.toolName)
                }
                TableColumn("Muster") { rule in
                    Text(rule.pattern ?? "–")
                        .font(.system(.body, design: .monospaced))
                }
                TableColumn("Gilt für") { rule in
                    Text(Self.scopeText(rule.scope))
                }
                TableColumn("Erstellt") { rule in
                    Text(rule.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
                TableColumn("") { rule in
                    Button("Löschen…") {
                        pendingDelete = rule
                    }
                }
            }
        }
        .padding()
        .sheet(isPresented: $showingNewRule) {
            NewRuleSheet(model: model)
        }
        .confirmationDialog(
            "Regel löschen?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { rule in
            Button("Löschen", role: .destructive) {
                model.deleteRule(rule.id)
            }
            Button("Abbrechen", role: .cancel) {}
        } message: { _ in
            Text("Passende Anfragen fragen danach wieder.")
        }
    }

    static func scopeText(_ scope: RuleScope) -> String {
        switch scope {
        case .project(let project): RuleText.scopeTitle(projectName: project.displayName)
        case .agentKind: "Alle Claude-Sessions"
        }
    }
}

/// The blocklist: its state and, if it is not confirmed yet, the confirmation sheet.
struct BlocklistSettingsView: View {
    let model: AppModel
    @State private var showingConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Diese Befehle und Pfade fragen immer, auch wenn eine Regel passt.")
            switch BlocklistStatus(blocklist: model.blocklistState, rules: model.rulesState) {
            case .confirmed(let blocklist):
                Text("Bestätigt.")
                    .foregroundStyle(.secondary)
                List(blocklist.entries, id: \.self) { entry in
                    Text(RuleText.blocklistEntry(entry))
                        .font(.system(.body, design: .monospaced))
                }
            case .notConfirmed:
                Text("Sperrliste nicht bestätigt. Automatische Regeln sind aus.")
                    .foregroundStyle(.orange)
                Button("Bestätigen…") {
                    showingConfirmation = true
                }
            case .missingOrDamaged:
                Text("Sperrliste fehlt oder ist beschädigt. Automatische Regeln sind aus.")
                    .foregroundStyle(.red)
                Button("Neu bestätigen…") {
                    showingConfirmation = true
                }
            }
        }
        .padding()
        .sheet(isPresented: $showingConfirmation) {
            BlocklistSheet(model: model)
        }
    }
}
