import AgentMonitorCore
import SwiftUI

/// The usage line at the bottom of the sidebar. A click shows the details (S8). Only `rateLimit` events are used.
struct UsageFooter: View {
    let usage: UsageState?
    @State private var showingDetails = false

    var body: some View {
        Button {
            showingDetails.toggle()
        } label: {
            Text(UsageText.summary(usage))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingDetails, arrowEdge: .top) {
            details
                .padding()
                .frame(minWidth: 240, alignment: .leading)
        }
    }

    @ViewBuilder
    private var details: some View {
        if let usage {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(usage.status.windows, id: \.key) { window in
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(UsageText.windowName(window.key)): \(window.utilization.map(UsageText.percent) ?? "–")")
                            .fontWeight(.medium)
                        if let resetsAt = window.resetsAt {
                            Text(UsageText.resetTime(resetsAt))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Status: \(UsageText.status(usage.status.status))")
                if usage.status.isUsingOverage == true {
                    Text("Überziehung aktiv")
                        .foregroundStyle(.orange)
                }
                Text(UsageText.age(of: usage.receivedAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("Noch keine Nutzungsdaten. Sie erscheinen nach der ersten Antwort von Claude.")
                .foregroundStyle(.secondary)
        }
    }
}
