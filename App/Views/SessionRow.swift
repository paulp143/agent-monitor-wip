import AgentMonitorCore
import SwiftUI

/// One session in the sidebar: name, status, and an orange marker when the user is needed.
struct SessionRow: View {
    let snapshot: SessionSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(snapshot.metadata.name)
                .lineLimit(1)
            HStack(spacing: 6) {
                if snapshot.status.needsYouReason != nil {
                    Circle()
                        .fill(.orange)
                        .frame(width: 8, height: 8)
                }
                Text(snapshot.status.label)
                    .font(.caption)
                    .foregroundStyle(snapshot.status.needsYouReason == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
            }
        }
    }
}

extension SessionStatus {
    /// The German status text (UI).
    var label: String {
        switch self {
        case .starting: "Bereit"
        case .running: "Arbeitet"
        case .idle: "Bereit"
        case .stopping: "Wird gestoppt"
        case .stopped: "Pausiert"
        case .needsYou(.permission): "Wartet auf Freigabe"
        case .needsYou(.question): "Wartet auf Antwort"
        case .needsYou(.turnEnded): "Wartet auf Eingabe"
        case .needsYou(.crashed): "Abgestürzt"
        case .needsYou(.error): "Fehler"
        }
    }
}
