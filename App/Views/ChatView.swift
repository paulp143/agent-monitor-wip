import AgentMonitorCore
import SwiftUI

/// The chat of one session: header with status and actions, the transcript, and the composer.
struct ChatView: View {
    @Bindable var model: AppModel
    let snapshot: SessionSnapshot

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            transcript
            Divider()
            ComposerView(model: model, snapshot: snapshot)
        }
        .navigationTitle(snapshot.metadata.name)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(snapshot.metadata.name)
                    .font(.title2)
                Text(snapshot.status.label)
                    .foregroundStyle(.secondary)
                Spacer()
                if snapshot.status == .running {
                    Button("Abbrechen") { model.interrupt(snapshot.id) }
                }
                if snapshot.status == .stopped || snapshot.status == .needsYou(.crashed) || snapshot.status == .needsYou(.error) {
                    Button("Fortsetzen") { model.resume(snapshot.id) }
                }
                if snapshot.status != .stopped && snapshot.status != .stopping {
                    Button("Stoppen") { model.stop(snapshot.id) }
                }
            }
            if snapshot.usedFallbackShell {
                Text("Login-Shell nicht erlaubt, /bin/zsh verwendet")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding()
    }

    @ViewBuilder
    private var transcript: some View {
        if let transcript = model.feeds[snapshot.id]?.transcript {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if let plan = transcript.latestPlan {
                            PlanView(plan: plan)
                        }
                        ForEach(transcript.items) { item in
                            TranscriptItemView(model: model, snapshot: snapshot, item: item)
                                .id(item.id)
                        }
                    }
                    .padding()
                }
                .onChange(of: transcript.items.count) { _, _ in
                    if let last = transcript.items.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The todo list of the agent. Shown only when the CLI delivered a plan (D9).
private struct PlanView: View {
    let plan: Plan

    var body: some View {
        DisclosureGroup("Aufgaben") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(plan.entries.enumerated()), id: \.offset) { _, entry in
                    Label(entry.content, systemImage: entry.status == .completed ? "checkmark.circle" : "circle")
                        .foregroundStyle(entry.status == .completed ? .secondary : .primary)
                }
            }
            .padding(.top, 4)
        }
    }
}
