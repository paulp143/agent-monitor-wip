import AgentMonitorCore
import SwiftUI

/// A question from Claude with one button per option. "Antworten" is enabled once every question has an answer, and
/// only while the request is pending in the store. Multi-select is not offered: each question takes one option.
struct QuestionView: View {
    let model: AppModel
    let snapshot: SessionSnapshot
    let question: UserQuestion
    let resolution: RequestResolution?
    let superseded: Bool
    @State private var picks: [String: String] = [:]

    private var isPending: Bool {
        snapshot.pendingRequests.contains { $0.id == question.id }
    }

    private var complete: Bool {
        question.questions.allSatisfy { picks[$0.text] != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Frage von Claude", systemImage: "questionmark.bubble")
                .font(.headline)
            ForEach(Array(question.questions.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 6) {
                    if let header = item.header {
                        Text(header)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(item.text)
                    HStack {
                        ForEach(Array(item.options.enumerated()), id: \.offset) { _, option in
                            optionButton(option, for: item.text)
                        }
                    }
                }
            }
            footer
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func optionButton(_ option: QuestionOption, for questionText: String) -> some View {
        let selected = picks[questionText] == option.label
        if isOpenForAnswer {
            Button(option.label) {
                picks[questionText] = option.label
            }
            .buttonStyle(.bordered)
            .tint(selected ? .accentColor : nil)
        } else {
            Text(option.label)
                .foregroundStyle(selected ? .primary : .secondary)
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let resolution {
            Text(ApprovalView.outcomeLabel(resolution))
                .foregroundStyle(.secondary)
        } else if superseded {
            Text("Überholt: Claude hat ohne Antwort weitergemacht.")
                .foregroundStyle(.secondary)
        } else {
            Button("Antworten") {
                var answers: [String: String] = [:]
                for item in question.questions {
                    answers[item.text] = picks[item.text]
                }
                model.respond(.answer(answers), requestId: question.id, in: snapshot.id)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!isPending || !complete)
        }
    }

    private var isOpenForAnswer: Bool {
        resolution == nil && !superseded && isPending
    }
}
