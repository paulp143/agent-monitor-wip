import AgentMonitorCore
import SwiftUI

/// The main window: sessions grouped by project on the left, the selected chat on the right.
struct ContentView: View {
    @Bindable var model: AppModel
    @State private var showingNewSession = false

    var body: some View {
        if let storageError = model.storageError {
            ContentUnavailableView("Datenordner nicht verfügbar", systemImage: "exclamationmark.triangle",
                                   description: Text(storageError))
                .frame(minWidth: 500, minHeight: 300)
        } else {
            NavigationSplitView {
                SessionSidebar(model: model, showingNewSession: $showingNewSession)
            } detail: {
                if let id = model.selection, let snapshot = model.snapshots[id] {
                    ChatView(model: model, snapshot: snapshot)
                } else {
                    ContentUnavailableView("Keine Session ausgewählt", systemImage: "bubble.left.and.bubble.right")
                }
            }
            .sheet(isPresented: $showingNewSession) {
                NewSessionSheet(model: model, isPresented: $showingNewSession)
            }
            .safeAreaInset(edge: .bottom) {
                if let message = model.transientMessage {
                    Button {
                        model.transientMessage = nil
                    } label: {
                        Text(message)
                            .padding(8)
                            .frame(maxWidth: .infinity)
                            .background(.regularMaterial)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(minWidth: 800, minHeight: 500)
        }
    }
}
