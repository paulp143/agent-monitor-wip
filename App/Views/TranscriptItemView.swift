import AgentMonitorCore
import SwiftUI

/// One entry of the chat.
struct TranscriptItemView: View {
    let model: AppModel
    let snapshot: SessionSnapshot
    let item: TranscriptItem

    var body: some View {
        switch item {
        case .user(_, let text, let isSynthetic, let skill, let control):
            HStack {
                Spacer(minLength: 60)
                VStack(alignment: .trailing, spacing: 2) {
                    if isSynthetic {
                        Text("Hinweis von Claude")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if let skill {
                            Text("Skill")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                            Text(Self.skillLabel(skill))
                                .textSelection(.enabled)
                            DisclosureGroup("Gesendeter Text") {
                                Text(text)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                            .font(.caption)
                        } else {
                            Text(text)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(10)
                    .background(isSynthetic ? Color.secondary.opacity(0.12) : Color.accentColor.opacity(0.15),
                                in: RoundedRectangle(cornerRadius: 10))
                    if let control {
                        Text(Self.controlLabel(control, model: model))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case .modelChange(_, let from, let to):
            Text(Self.modelChangeLabel(from: from, to: to))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        case .assistant(_, let markdown):
            if LongAgentText.isLong(markdown) {
                LongAgentText(markdown: markdown)
            } else {
                MarkdownView(markdown: markdown)
            }
        case .thinking(_, let text):
            ThinkingView(text: text)
        case .tool(_, let call, let result):
            ToolCallView(call: call, result: result)
        case .permission(_, let request, let resolution, let superseded):
            ApprovalView(model: model, snapshot: snapshot, request: request, resolution: resolution, superseded: superseded)
        case .question(_, let question, let resolution, let superseded):
            QuestionView(model: model, snapshot: snapshot, question: question, resolution: resolution, superseded: superseded)
        case .turnEnd(_, let end):
            Text(Self.turnLabel(end.outcome))
                .font(.caption)
                .foregroundStyle(.secondary)
        case .error(_, let message, let code, let origin):
            Label(HostNoticeText.errorText(message: message, code: code, origin: origin), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
                .textSelection(.enabled)
        case .lifecycle(_, let code):
            Text(LifecycleText.label(code))
                .font(.caption)
                .foregroundStyle(.secondary)
        case .diagnostics(_, let lines):
            DisclosureGroup("Diagnose") {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    static func turnLabel(_ outcome: TurnOutcome) -> String {
        switch outcome {
        case .completed: "Antwort beendet"
        case .failed: "Fehler im Zug"
        case .interrupted: "Abgebrochen"
        }
    }

    /// „Modell gewechselt: Haiku → Sonnet“. A missing `from` is the CLI default.
    static func modelChangeLabel(from: String?, to: String) -> String {
        let name: (String?) -> String = { raw in
            guard let raw else { return "Standard" }
            return ClaudeModel(rawValue: raw).map(ModelText.name) ?? raw
        }
        return "Modell gewechselt: \(name(from)) → \(name(to))"
    }

    /// „/name arguments“, the label of a skill message.
    /// Where a message came from: the control channel, and the session that sent it when that session is known (D17).
    static func controlLabel(_ origin: ControlOrigin, model: AppModel) -> String {
        guard let caller = origin.callerSession, let name = model.snapshots[caller]?.metadata.name else {
            return "Über die CLI gesendet"
        }
        return "Von Session „\(name)“ über die CLI gesendet"
    }

    static func skillLabel(_ skill: SkillUse) -> String {
        "/\(skill.name) \(skill.arguments)".trimmingCharacters(in: .whitespaces)
    }
}
