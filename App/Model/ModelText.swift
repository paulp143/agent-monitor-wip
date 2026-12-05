import AgentMonitorCore

/// German labels of the model choice (S6, Q4). The CLI alias is stored; the label is for the UI only.
enum ModelText {
    static func name(_ model: ClaudeModel) -> String {
        switch model {
        case .opus: "Opus"
        case .sonnet: "Sonnet"
        case .haiku: "Haiku"
        }
    }

    /// The chat header label of a stored model value. An absent or unknown value is shown as the default, because
    /// the CLI then starts without `--model`.
    static func header(stored: String?) -> String {
        guard let stored, let model = ClaudeModel(rawValue: stored) else {
            return "Modell: Standard"
        }
        return "Modell: \(name(model))"
    }
}
