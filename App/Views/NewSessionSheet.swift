import SwiftUI
import UniformTypeIdentifiers

/// Chooses a project folder and an optional name, then starts a session.
struct NewSessionSheet: View {
    @Bindable var model: AppModel
    @Binding var isPresented: Bool
    @State private var folder: URL?
    @State private var name = ""
    @State private var error: String?
    @State private var choosingFolder = false
    @State private var starting = false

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
            if let error {
                Text(error).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                folder = url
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
        starting = true
        Task {
            do {
                try await model.createSession(in: folder, name: name.isEmpty ? nil : name)
                isPresented = false
            } catch let failure as UserFacingError {
                error = failure.message
            } catch {
                self.error = "Die Session konnte nicht gestartet werden."
            }
            starting = false
        }
    }
}
