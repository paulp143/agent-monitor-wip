import AgentMonitorCore
import SwiftUI

/// Creates an allow rule from a pending request (S7). The rule is saved first; then the request is allowed as the
/// user's own answer (a button press, S5). The live check shows whether the rule fits this request.
struct RuleSheet: View {
    let model: AppModel
    let snapshot: SessionSnapshot
    let request: PermissionRequest
    @Environment(\.dismiss) private var dismiss
    @State private var pattern: String
    @State private var forThisProject = true
    @State private var errorMessage: String?

    init(model: AppModel, snapshot: SessionSnapshot, request: PermissionRequest) {
        self.model = model
        self.snapshot = snapshot
        self.request = request
        _pattern = State(initialValue: Self.initialPattern(for: request, project: snapshot.metadata.project))
    }

    /// The exact command, or the path relative to the project, so that the default rule is as narrow as possible.
    static func initialPattern(for request: PermissionRequest, project: Project) -> String {
        switch request.toolName {
        case "Bash":
            return request.input["command"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        case "Read", "Edit":
            return relativePath(of: request, project: project) ?? ""
        default:
            return ""
        }
    }

    private static func relativePath(of request: PermissionRequest, project: Project) -> String? {
        guard let filePath = request.input["file_path"]?.stringValue else { return nil }
        return RealpathResolver().relativePath(filePath, root: project.path)
    }

    private var usesPattern: Bool { RuleText.patternToolNames.contains(request.toolName) }
    private var trimmedPattern: String { pattern.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var scope: RuleScope {
        forThisProject ? .project(snapshot.metadata.project) : .agentKind(.claude)
    }

    /// The pattern as a rule glob, or nil if it is invalid. Bash is matched as a command, Read and Edit as a path.
    private var glob: RuleGlob? {
        switch request.toolName {
        case "Bash": RuleGlob(pattern: trimmedPattern, mode: .command)
        case "Read", "Edit": RuleGlob(pattern: trimmedPattern, mode: .path)
        default: nil
        }
    }

    private var compound: Bool {
        request.toolName == "Bash" && CommandShape.isCompound(trimmedPattern)
    }

    /// The subject of the request that the glob is compared with.
    private var subject: String? {
        switch request.toolName {
        case "Bash": request.input["command"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        case "Read", "Edit": Self.relativePath(of: request, project: snapshot.metadata.project)
        default: nil
        }
    }

    private var fits: Bool {
        guard let glob else { return false }
        if let subject { return glob.matches(subject) }
        return false
    }

    private var onBlocklist: Bool {
        guard case .confirmed(let blocklist) = model.blocklistState else { return false }
        let relative = Self.relativePath(of: request, project: snapshot.metadata.project)
        return blocklist.match(request, relativePath: relative) != nil
    }

    /// Save is disabled for a compound command and for an invalid pattern.
    private var canSave: Bool {
        if !usesPattern { return true }
        return !trimmedPattern.isEmpty && glob != nil && !compound
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Immer erlauben")
                .font(.headline)
            LabeledContent("Werkzeug") {
                Text(request.toolName)
                    .font(.system(.body, design: .monospaced))
            }
            if usesPattern {
                TextField("Muster", text: $pattern)
                    .font(.system(.body, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
            }
            LabeledContent("Gilt für") {
                Picker("Gilt für", selection: $forThisProject) {
                    Text(RuleText.scopeTitle(projectName: snapshot.metadata.project.displayName)).tag(true)
                    Text("Alle Claude-Sessions").tag(false)
                }
                .labelsHidden()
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
                Button("Speichern und erlauben") {
                    save()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    @ViewBuilder
    private var checkLines: some View {
        if compound {
            Text("Befehle mit |, &&, ;, Umleitungen oder $ werden nie automatisch erlaubt.")
                .foregroundStyle(.orange)
        } else if usesPattern && glob == nil && !trimmedPattern.isEmpty {
            Text("Das Muster ist ungültig. Pfade müssen relativ zum Projekt sein und dürfen kein .. enthalten.")
                .foregroundStyle(.orange)
        } else if onBlocklist {
            Text("Steht auf der Sperrliste – diese Regel greift nie.")
                .foregroundStyle(.orange)
        } else if usesPattern {
            Text(fits ? "Passt auf diese Anfrage" : "Passt nicht auf diese Anfrage")
                .foregroundStyle(.secondary)
        }
    }

    private func save() {
        do {
            try model.saveRule(toolName: request.toolName, pattern: usesPattern ? trimmedPattern : nil, scope: scope)
        } catch {
            errorMessage = error.message
            return
        }
        model.respond(.allow, requestId: request.id, in: snapshot.id)
        dismiss()
    }
}
