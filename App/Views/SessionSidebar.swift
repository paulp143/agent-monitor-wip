import AgentMonitorCore
import SwiftUI

/// Sessions grouped by project (D10). The toolbar button opens the new-session sheet.
struct SessionSidebar: View {
    @Bindable var model: AppModel
    @Binding var showingNewSession: Bool
    @State private var renaming: SessionSnapshot?
    @State private var newName = ""
    @State private var deleting: SessionSnapshot?
    @State private var settingsProject: Project?

    var body: some View {
        List(selection: $model.selection) {
            ForEach(model.groups) { group in
                Section {
                    ForEach(SessionHierarchy.ordered(group.sessions), id: \.snapshot.id) { node in
                        let snapshot = node.snapshot
                        SessionRow(snapshot: snapshot, parentName: node.parentName)
                            .padding(.leading, CGFloat(node.depth) * 16)
                            .tag(snapshot.id)
                            .contextMenu {
                                Button("Umbenennen") {
                                    newName = snapshot.metadata.name
                                    renaming = snapshot
                                }
                                if !snapshot.hasLiveProcess {
                                    Button("Fortsetzen") { model.resume(snapshot.id) }
                                }
                                if snapshot.hasLiveProcess && snapshot.status != .stopping {
                                    Button("Stoppen") { model.stop(snapshot.id) }
                                }
                                Button("Löschen…", role: .destructive) {
                                    deleting = snapshot
                                }
                                .disabled(snapshot.hasLiveProcess)
                                .help(snapshot.hasLiveProcess ? "Zuerst stoppen" : "")
                            }
                    }
                } header: {
                    Text(group.project.displayName)
                        .contextMenu {
                            Button("Projekteinstellungen…") { settingsProject = group.project }
                        }
                }
            }
        }
        .sheet(item: $settingsProject) { project in
            ProjectSettingsSheet(model: model, project: project)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                if let notice = RestoreNoticeText.skipped(count: model.skippedOnRestore) {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                UsageFooter(usage: model.usage)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        .toolbar {
            Button {
                showingNewSession = true
            } label: {
                Label("Neue Session", systemImage: "plus")
            }
        }
        .confirmationDialog(
            "Session „\(deleting?.metadata.name ?? "")“ löschen?",
            isPresented: Binding(
                get: { deleting != nil },
                set: { if !$0 { deleting = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Löschen", role: .destructive) {
                if let deleting {
                    model.delete(deleting.id)
                }
                deleting = nil
            }
            Button("Abbrechen", role: .cancel) {
                deleting = nil
            }
        } message: {
            Text("Der Verlauf dieser Session wird aus Sylvr entfernt. Das kann nicht rückgängig gemacht werden. Claudes eigener Verlauf in ~/.claude bleibt erhalten.")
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
