import AgentMonitorCore
import SwiftUI
import UniformTypeIdentifiers

/// The project settings (S8): instructions for new sessions and the context files, read from `<project>/.sylvr`.
struct ProjectSettingsSheet: View {
    @Bindable var model: AppModel
    let project: Project
    @Environment(\.dismiss) private var dismiss
    @State private var instructionsText = ""
    @State private var config = ProjectConfig(instructions: nil, contextFiles: [], issues: [])
    @State private var error: String?
    @State private var choosingFile = false

    var body: some View {
        TabView {
            Tab("Anweisungen", systemImage: "text.alignleft") {
                instructionsTab
            }
            Tab("Kontextdateien", systemImage: "doc.on.doc") {
                contextTab
            }
            Tab("Skills", systemImage: "wand.and.stars") {
                skillsTab
            }
        }
        .frame(minWidth: 620, minHeight: 460)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Abbrechen") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Sichern") { saveInstructions() }
            }
        }
        .onAppear(perform: reload)
    }

    private var instructionsTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $instructionsText)
                .font(.body)
                .frame(minHeight: 260)
                .border(.separator)
            Text("Gilt für neue Sessions in diesem Projekt.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error {
                Text(error).foregroundStyle(.red)
            }
        }
        .padding()
    }

    private var contextTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !config.issues.isEmpty {
                ForEach(config.issues.indices, id: \.self) { index in
                    Text(ProjectText.issue(config.issues[index])).foregroundStyle(.orange)
                }
            }
            List {
                ForEach(config.contextFiles, id: \.path) { file in
                    HStack {
                        Text(file.path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(ProjectText.status(file.status))
                            .foregroundStyle(Self.isIncluded(file.status) ? .primary : .secondary)
                            .font(.caption)
                        Button("Entfernen") { remove(file.path) }
                    }
                }
            }
            HStack {
                Button("Hinzufügen…") { choosingFile = true }
                Spacer()
                Text("\(ProjectText.kilobytes(config.includedByteCount)) von \(ProjectText.kilobytes(ProjectConfig.contextBudget))")
                    .foregroundStyle(.secondary)
            }
            if let error {
                Text(error).foregroundStyle(.red)
            }
        }
        .padding()
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url): add(url)
            case .failure(let failure): error = "Die Datei konnte nicht gewählt werden: \(failure.localizedDescription)"
            }
        }
    }

    private static func isIncluded(_ status: ContextFileStatus) -> Bool {
        if case .included = status { return true }
        return false
    }

    private var skillsTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            List {
                ForEach(config.skills.indices, id: \.self) { index in
                    let status = config.skills[index]
                    HStack {
                        Text(Self.skillName(status)).fontWeight(.medium)
                        Spacer()
                        Text(ProjectText.skillStatus(status))
                            .font(.caption)
                            .foregroundStyle(Self.isReady(status) ? .primary : .secondary)
                    }
                }
            }
            Text("Skills stehen in .sylvr/skills/<name>/SKILL.md. Sie werden erst nach der Freigabe der Anweisungen angeboten.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
    }

    private static func skillName(_ status: SkillStatus) -> String {
        switch status {
        case .ready(let skill): return skill.name
        case .refused(let name, _): return name
        }
    }

    private static func isReady(_ status: SkillStatus) -> Bool {
        if case .ready = status { return true }
        return false
    }

    private func reload() {
        config = model.projectConfig(for: project)
        instructionsText = config.instructions ?? ""
    }

    private func saveInstructions() {
        do {
            try model.saveInstructions(instructionsText, for: project)
            dismiss()
        } catch {
            self.error = error.message
        }
    }

    /// Adds a file of the project to `context.json` and reloads the statuses. The file must be inside the project.
    private func add(_ url: URL) {
        guard let relative = RealpathResolver().relativePath(url.path(percentEncoded: false), root: project.path) else {
            error = "Liegt außerhalb des Projekts."
            return
        }
        var paths = config.contextFiles.map(\.path)
        guard !paths.contains(relative) else { return }
        paths.append(relative)
        write(paths)
    }

    private func remove(_ path: String) {
        write(config.contextFiles.map(\.path).filter { $0 != path })
    }

    /// Writes the list at once, so that the statuses shown are the saved ones.
    private func write(_ paths: [String]) {
        do {
            try model.saveContextFiles(paths, for: project)
            error = nil
            reload()
        } catch {
            self.error = error.message
        }
    }
}
