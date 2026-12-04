import AgentMonitorCore

/// German UI text of the host notices. The switch over `HostNoticeCode` has no `default`: a new code does not build
/// until it has a text. Only messages of the CLI (no `host.` code) are shown as they arrive.
enum HostNoticeText {
    static func errorText(message: String, code: String?) -> String {
        guard let code else { return message }
        guard let notice = HostNoticeCode(rawValue: code) else {
            return code.hasPrefix("host.") ? "Ein interner Fehler ist aufgetreten." : message
        }
        switch notice {
        case .launchFailed: return "Claude konnte nicht gestartet werden."
        case .logWriteFailed: return "Das Session-Log konnte nicht geschrieben werden."
        case .metadataWriteFailed: return "Die Session-Daten konnten nicht gespeichert werden."
        }
    }
}
