import AgentMonitorCore

/// German UI text of the host notices. The switch over `HostNoticeCode` has no `default`: a new code does not build
/// until it has a text. Only host-origin errors get that text; a CLI error is shown with its own message, even if its
/// code equals a host code.
enum HostNoticeText {
    static func errorText(message: String, code: String?, origin: NoticeOrigin) -> String {
        guard origin == .host, let code else { return message }
        guard let notice = HostNoticeCode(rawValue: code) else {
            return "Ein interner Fehler ist aufgetreten."
        }
        switch notice {
        case .launchFailed: return "Claude konnte nicht gestartet werden."
        case .logWriteFailed: return "Das Session-Log konnte nicht geschrieben werden."
        case .metadataWriteFailed: return "Die Session-Daten konnten nicht gespeichert werden."
        case .stdinWriteFailed: return "Der Prompt konnte nicht an Claude übergeben werden."
        case .logLimitReached: return "Protokollgrenze erreicht. Ab hier wird nichts mehr gespeichert."
        case .unknownModel: return "Das gespeicherte Modell ist unbekannt. Claude startet mit der Standardauswahl."
        case .autoRuleFailed: return "Die Regel konnte nicht angewendet werden. Bitte selbst entscheiden."
        case .instructionsNotApplied: return "Die Projektanweisungen wurden nicht übernommen. Die Session läuft ohne sie."
        case .modelSwitchFailed: return "Das Modell konnte nicht gewechselt werden. Die Session läuft mit dem bisherigen Modell weiter."
        case .resumedFromControl: return "Die Session war gestoppt und wurde über die CLI fortgesetzt."
        case .ruleEvaluationTimedOut: return "Die Regelprüfung hat zu lange gedauert. Bitte selbst entscheiden."
        case .stdinWriteTimedOut: return "Claude hat seine Eingabe nicht rechtzeitig gelesen. Die Session wurde gestoppt."
        case .duplicateRequestId: return "Claude hat eine Anfrage-ID wiederholt. Falls Claude wartet, bitte den Turn abbrechen."
        }
    }
}
