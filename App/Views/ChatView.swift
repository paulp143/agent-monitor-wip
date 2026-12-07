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

    /// „Modell: Sonnet ▾“. Switching needs an idle session, or a stopped one, which only changes the stored model (S8).
    private var modelMenu: some View {
        let canSwitch = snapshot.canSend || !snapshot.hasLiveProcess
        return Menu {
            ForEach(ClaudeModel.allCases, id: \.self) { choice in
                Button(ModelText.name(choice)) { model.switchModel(snapshot.id, to: choice) }
            }
        } label: {
            Text(ModelText.header(stored: snapshot.metadata.model) + " ▾")
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!canSwitch)
        .help(canSwitch ? "" : "Nur möglich, wenn Claude nicht arbeitet.")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(snapshot.metadata.name)
                    .font(.title2)
                Text(snapshot.status.label)
                    .foregroundStyle(.secondary)
                modelMenu
                Spacer()
                if snapshot.status == .running {
                    Button("Abbrechen") { model.interrupt(snapshot.id) }
                }
                if !snapshot.hasLiveProcess {
                    Button("Fortsetzen") { model.resume(snapshot.id) }
                }
                if snapshot.hasLiveProcess && snapshot.status != .stopping {
                    Button("Stoppen") { model.stop(snapshot.id) }
                }
            }
            if snapshot.usedFallbackShell {
                Text("Login-Shell nicht erlaubt, /bin/zsh verwendet")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if snapshot.logFull {
                Text("Protokoll voll (100 MB): Neue Ereignisse werden angezeigt, aber nicht mehr gespeichert.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding()
    }

    /// After a notification click, the first pending card; otherwise the newest item. The reveal waits until the
    /// card is in the transcript, so a chat that is still loading scrolls once it has arrived.
    private func scrollToLatest(_ transcript: Transcript, proxy: ScrollViewProxy) {
        if model.revealRequest == snapshot.id, let card = firstPendingCard(in: transcript) {
            proxy.scrollTo(card, anchor: .center)
            model.finishReveal()
            return
        }
        if let last = transcript.items.last {
            proxy.scrollTo(last.id, anchor: .bottom)
        }
    }

    /// The item id of the first request that is still pending, if it is in the transcript.
    private func firstPendingCard(in transcript: Transcript) -> Int? {
        guard let pending = snapshot.pendingRequests.first?.id else { return nil }
        return transcript.items.first { item in
            switch item {
            case .permission(_, let request, nil, _): request.id == pending
            case .question(_, let question, nil, _): question.id == pending
            default: false
            }
        }?.id
    }

    @ViewBuilder
    private var transcript: some View {
        if let transcript = model.feeds[snapshot.id]?.transcript {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if let cursor = model.olderCursors[snapshot.id] {
                            if cursor.canLoadMore {
                                let loading = model.loadingOlder.contains(snapshot.id)
                                Button(loading ? "Lädt…" : "Ältere laden") { model.loadOlder(snapshot.id) }
                                    .disabled(loading)
                            } else {
                                Text("Ältere Einträge nicht geladen (Grenze 64 MB erreicht).")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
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
                .onAppear { scrollToLatest(transcript, proxy: proxy) }
                .onChange(of: transcript.items.count) { _, _ in
                    if let anchor = model.takeOlderAnchor(snapshot.id) {
                        proxy.scrollTo(anchor, anchor: .top)
                    } else {
                        scrollToLatest(transcript, proxy: proxy)
                    }
                }
                // A notification click for the session already selected changes only the request, not the items.
                .onChange(of: model.revealRequest) { _, request in
                    guard request == snapshot.id else { return }
                    scrollToLatest(transcript, proxy: proxy)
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
