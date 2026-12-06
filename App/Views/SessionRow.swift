import AgentMonitorCore
import SwiftUI

/// One session in the sidebar: name, status, and an orange marker when the user is needed. A session started through
/// the control channel carries a CLI badge; a session started by another session names it (Q4).
struct SessionRow: View {
    let snapshot: SessionSnapshot
    /// The name of the session that started this one through the control channel, if it is listed.
    var parentName: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(snapshot.metadata.name)
                    .lineLimit(1)
                if snapshot.metadata.control != nil {
                    Text("CLI")
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
            }
            if let parentName {
                Text("Gestartet von „\(parentName)“")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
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
