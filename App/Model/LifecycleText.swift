import AgentMonitorCore

/// German UI text of the lifecycle notices. Exhaustive without `default`: a new code does not build until it has a text.
enum LifecycleText {
    static func label(_ code: LifecycleNoticeCode) -> String {
        switch code {
        case .processStarted: "Prozess gestartet"
        case .stopRequested: "Stopp angefordert"
        case .processExited: "Prozess beendet"
        }
    }
}
