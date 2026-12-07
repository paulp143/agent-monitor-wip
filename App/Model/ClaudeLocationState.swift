import AgentMonitorCore

/// What the settings show about the claude executable (S1).
enum ClaudeLocationState: Equatable {
    case unknown
    case searching
    case found(ExecutableLocation)
    case failed(ExecutableLocatorError)

    /// German UI text.
    var summary: String {
        switch self {
        case .unknown, .searching: "claude wird gesucht…"
        case .found(let location): "Verwendet: \(location.path)"
        case .failed(.configuredPathNotExecutable): "Der eingestellte Pfad ist nicht ausführbar."
        case .failed: "claude wurde nicht gefunden."
        }
    }

    /// Where the path comes from, or nil.
    var sourceText: String? {
        guard case .found(let location) = self else { return nil }
        switch location.source {
        case .configured: return "aus den Einstellungen oder dem Startargument"
        case .searchDirectory: return "im Suchpfad gefunden"
        case .loginShell: return location.usedFallbackShell
            ? "über die Login-Shell gefunden (Fallback /bin/zsh)" : "über die Login-Shell gefunden"
        }
    }
}
