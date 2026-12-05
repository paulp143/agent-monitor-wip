import AgentMonitorCore
import SwiftUI

/// A permission request. The buttons act only while the request is pending in the store. A resolved or
/// superseded request shows its outcome instead. Nothing is answered without a button press.
struct ApprovalView: View {
    let model: AppModel
    let snapshot: SessionSnapshot
    let request: PermissionRequest
    let resolution: RequestResolution?
    let superseded: Bool
    @State private var showingBlocklist = false
    @State private var showingRule = false

    private var isPending: Bool {
        snapshot.pendingRequests.contains { $0.id == request.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Freigabe: \(request.toolName)", systemImage: "hand.raised")
                .font(.headline)
            if let description = request.description {
                Text(description)
            }
            Self.detail(of: request.input)
            footer
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .sheet(isPresented: $showingBlocklist) {
            BlocklistSheet(model: model) {
                showingRule = true
            }
        }
        .sheet(isPresented: $showingRule) {
            RuleSheet(model: model, snapshot: snapshot, request: request)
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let resolution {
            Text(Self.outcomeLabel(resolution))
                .foregroundStyle(.secondary)
        } else if superseded {
            Text("Überholt: Claude hat ohne Antwort weitergemacht.")
                .foregroundStyle(.secondary)
        } else {
            HStack {
                Button("Erlauben") {
                    model.respond(.allow, requestId: request.id, in: snapshot.id)
                }
                .buttonStyle(.borderedProminent)
                Button("Ablehnen") {
                    model.respond(.deny(message: "Vom Nutzer abgelehnt."), requestId: request.id, in: snapshot.id)
                }
                if RuleText.ruleToolNames.contains(request.toolName) {
                    Button("Immer erlauben…") {
                        if case .confirmed = model.blocklistState {
                            showingRule = true
                        } else {
                            showingBlocklist = true
                        }
                    }
                }
            }
            .disabled(!isPending)
        }
    }

    /// The input: a Bash command and an Edit diff are shown first, then the whole input as JSON.
    @ViewBuilder
    static func detail(of input: JSONValue) -> some View {
        let object = input.objectValue ?? [:]
        if let command = object["command"]?.stringValue {
            Text(command)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        }
        if let old = object["old_string"]?.stringValue, let new = object["new_string"]?.stringValue {
            DiffView(lines: LineDiff.lines(old: old, new: new))
        }
        Text(ToolCallView.pretty(input))
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
            .foregroundStyle(.secondary)
    }

    static func outcomeLabel(_ resolution: RequestResolution) -> String {
        // An automatic allow is never shown as a user's "Erlaubt" (D15).
        if resolution.decidedBy == .autoRule, resolution.outcome == .allowed {
            return RuleText.autoAllowLabel(resolution.ruleSummary)
        }
        return switch resolution.outcome {
        case .allowed: "Erlaubt"
        case .denied: "Abgelehnt"
        case .answered: "Beantwortet"
        case .cancelled: "Abgebrochen"
        }
    }
}
