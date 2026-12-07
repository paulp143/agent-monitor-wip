import AgentMonitorCore
import AppKit
import SwiftUI

/// The Settings window (⌘,): the auto rules, the blocklist (S7) and the claude path (S1).
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            RulesSettingsView(model: model)
                .tabItem { Label("Regeln", systemImage: "checkmark.shield") }
            BlocklistSettingsView(model: model)
                .tabItem { Label("Sperrliste", systemImage: "hand.raised") }
            ClaudeSettingsView(model: model)
                .tabItem { Label("Claude", systemImage: "terminal") }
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

/// The claude executable: what was found, and a path typed or chosen by the user (S1).
struct ClaudeSettingsView: View {
    let model: AppModel
    @State private var path = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Programm claude").font(.headline)
            Text(model.claudeLocation.summary)
            if let source = model.claudeLocation.sourceText {
                Text(source)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.claudeSetting == .unreadable {
                Text("Die Einstellungsdatei ist beschädigt. claude wird automatisch gesucht.")
                    .foregroundStyle(.orange)
            }
            HStack {
                TextField("Automatisch suchen", text: $path)
                    .font(.system(.body, design: .monospaced))
                Button("Auswählen…") { choose() }
            }
            .disabled(model.claudePathArgument != nil)
            HStack {
                Button("Übernehmen") { error = model.setClaudePath(path) }
                Button("Automatisch suchen") {
                    error = model.resetClaudePath()
                    path = ""
                }
            }
            .disabled(model.claudePathArgument != nil)
            if let error {
                Text(error).foregroundStyle(.red)
            }
            if model.claudePathArgument != nil {
                Text("Das Startargument --claude-path hat Vorrang.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("Der Pfad wird beim nächsten Start einer Sitzung verwendet.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .onAppear {
            model.refreshClaudeLocation()
            if case .loaded(let settings) = model.claudeSetting {
                path = settings.claudePath ?? ""
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            path = url.path(percentEncoded: false)
        }
    }
}
