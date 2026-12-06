import AgentMonitorCore
import SwiftUI
import UniformTypeIdentifiers

/// Chooses a project folder and an optional name, then starts a session.
struct NewSessionSheet: View {
    @Bindable var model: AppModel
    @Binding var isPresented: Bool
    @State private var folder: URL?
    @State private var name = ""
    /// nil is the CLI default, which starts without `--model`.
    @State private var modelChoice: ClaudeModel?
    @State private var error: String?
    @State private var choosingFolder = false
    @State private var starting = false
    /// The project's instructions for the chosen folder, nil if the folder has none (S8).
    @State private var instructions: SessionInstructions?
    @State private var useInstructions = true
    /// Instructions the user has not approved yet: the trust sheet asks before the session starts (S8, Q3).
    @State private var untrusted: SessionInstructions?

    var body: some View {
        Form {
            LabeledContent("Ordner") {
                HStack {
                    Text(folder?.path(percentEncoded: false) ?? "Kein Ordner gewählt")
                        .foregroundStyle(folder == nil ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Button("Wählen…") { choosingFolder = true }
                }
            }
            TextField("Name (optional)", text: $name)
            if instructions != nil, let folder {
                Toggle("Projektanweisungen verwenden", isOn: $useInstructions)
                LabeledContent("Enthält") {
                    Text(Self.summary(model.projectConfig(for: Project(directory: folder))))
                        .foregroundStyle(.secondary)
                }
                .opacity(useInstructions ? 1 : 0.5)
            }
            Picker("Modell", selection: $modelChoice) {
                Text("Standard (Claude-Einstellung)").tag(nil as ClaudeModel?)
                ForEach(ClaudeModel.allCases, id: \.self) { model in
                    Text(ModelText.name(model)).tag(model as ClaudeModel?)
                }
            }
            if let error {
                Text(error).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480)
        .sheet(isPresented: Binding(get: { untrusted != nil }, set: { if !$0 { untrusted = nil } })) {
            if let folder, let candidate = untrusted {
                TrustSheet(
                    project: Project(directory: folder),
                    instructions: candidate,
                    skillNames: model.availableSkillNames(for: Project(directory: folder)),
                    onUse: {
                        untrusted = nil
                        approveAndStart(candidate)
                    },
                    onWithout: {
                        untrusted = nil
                        create(instructions: nil)
                    },
                    onCancel: { untrusted = nil }
                )
            }
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                folder = url
                instructions = model.instructions(for: Project(directory: url))
                useInstructions = instructions != nil
                error = nil
            case .failure(let failure):
                error = "Der Ordner konnte nicht gewählt werden: \(failure.localizedDescription)"
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Abbrechen") { isPresented = false }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Starten") { start() }
                    .disabled(folder == nil || starting)
            }
        }
    }

    private func start() {
        guard let folder else { return }
        guard let chosen = useInstructions ? instructions : nil else {
            create(instructions: nil)
            return
        }
        if model.isTrusted(chosen, for: Project(directory: folder)) {
            create(instructions: chosen)
        } else {
            untrusted = chosen
        }
    }

    private func approveAndStart(_ candidate: SessionInstructions) {
        guard let folder else { return }
        do {
            try model.approve(candidate, for: Project(directory: folder))
        } catch {
            self.error = error.message
            return
        }
        create(instructions: candidate)
    }

    private func create(instructions chosen: SessionInstructions?) {
        guard let folder else { return }
        starting = true
        Task {
            do {
                try await model.createSession(in: folder, name: name.isEmpty ? nil : name, model: modelChoice,
                                              instructions: chosen)
                isPresented = false
            } catch let failure as UserFacingError {
                error = failure.message
            } catch {
                self.error = "Die Session konnte nicht gestartet werden."
            }
            starting = false
        }
    }

    /// „Anweisungen · 2 Kontextdateien · 1 Skill“, the summary of what the session will receive.
    private static func summary(_ config: ProjectConfig) -> String {
        var parts = ["Anweisungen"]
        let included = config.contextFiles.filter { if case .included = $0.status { return true } else { return false } }.count
        if included > 0 {
            parts.append("\(included) Kontextdatei\(included == 1 ? "" : "en")")
        }
        let ready = config.skills.filter { if case .ready = $0 { return true } else { return false } }.count
        if ready > 0 {
            parts.append("\(ready) Skill\(ready == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }
}
