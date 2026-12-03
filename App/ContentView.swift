import AgentMonitorCore
import SwiftUI

/// Platzhalter-Hauptansicht: leere Sidebar und ein Detailbereich.
struct ContentView: View {
    var body: some View {
        NavigationSplitView {
            ContentUnavailableView("Keine Sessions", systemImage: "tray")
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            Text("Unterstützte Agents: \(AgentKind.allCases.map(\.rawValue).joined(separator: ", "))")
                .foregroundStyle(.secondary)
        }
        .frame(minWidth: 700, minHeight: 450)
    }
}

#Preview {
    ContentView()
}
