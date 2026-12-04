import AgentMonitorCore
import SwiftUI

/// Sessions grouped by project (D10). The toolbar button opens the new-session sheet.
struct SessionSidebar: View {
    @Bindable var model: AppModel
    @Binding var showingNewSession: Bool
    @State private var renaming: SessionSnapshot?
    @State private var newName = ""

    var body: some View {
        List(selection: $model.selection) {
            ForEach(model.groups) { group in
                Section(group.project.displayName) {
                    ForEach(group.sessions) { snapshot in
                        SessionRow(snapshot: snapshot)
                            .tag(snapshot.id)
                            .contextMenu {
                                Button("Umbenennen") {
                                    newName = snapshot.metadata.name
                                    renaming = snapshot
                                }
                                if snapshot.status == .stopped || snapshot.status.needsYouReason == .crashed {
                                    Button("Fortsetzen") { model.resume(snapshot.id) }
                                }
                                if snapshot.status != .stopped && snapshot.status != .stopping {
                                    Button("Stoppen") { model.stop(snapshot.id) }
                                }
                            }
                    }
                }
            }
        }
        .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        .toolbar {
            Button {
                showingNewSession = true
            } label: {
                Label("Neue Session", systemImage: "plus")
            }
        }
        .alert("Umbenennen", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("Name", text: $newName)
            Button("Sichern") {
                if let renaming, !newName.isEmpty {
                    model.rename(renaming.id, to: newName)
                }
                renaming = nil
            }
            Button("Abbrechen", role: .cancel) {
                renaming = nil
            }
        }
    }
}
