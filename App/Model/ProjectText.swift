import AgentMonitorCore

/// German UI text of the project files (S8). Core carries reason codes only.
enum ProjectText {
    /// The status of a context file in the list.
    static func status(_ status: ContextFileStatus) -> String {
        switch status {
        case .included: return "Wird übergeben"
        case .skipped(.overBudget): return "Zu groß – wird nicht übergeben"
        case .skipped(.refused(let refusal)): return refusalText(refusal)
        }
    }

    static func refusalText(_ refusal: ProjectFileRefusal) -> String {
        switch refusal {
        case .invalidPath: return "Ungültiger Pfad"
        case .outsideProject: return "Liegt außerhalb des Projekts"
        case .notFound: return "Nicht gefunden"
        case .notRegularFile, .notUTF8: return "Keine Textdatei"
        case .tooLarge: return "Zu groß – wird nicht übergeben"
        case .unreadable: return "Nicht lesbar"
        case .blocked: return "Geschützte Datei (z. B. .env) – wird nie übergeben"
        case .containsMarker: return "Enthält die Markierung </sylvr-context> – wird nicht übergeben"
        }
    }

    /// A problem with the `.sylvr` folder.
    static func issue(_ issue: ProjectConfigIssue) -> String {
        switch issue {
        case .instructionsRefused: return "Die Anweisungen können nicht gelesen werden und werden nicht übergeben."
        case .contextListRefused: return "Die Kontextliste kann nicht gelesen werden. Keine Kontextdateien werden übergeben."
        case .contextListCorrupt: return "Die Kontextliste ist beschädigt. Keine Kontextdateien werden übergeben."
        }
    }

    /// Why `.sylvr` could not be written.
    static func writeError(_ error: any Error) -> String {
        switch error as? ProjectConfigWriteError {
        case .symlinkedSylvr: return ".sylvr ist ein symbolischer Link und wird nicht beschrieben."
        case .tooLarge: return "Die Anweisungen sind größer als 50 KB."
        case .invalidEntry: return "Ein Kontextpfad ist ungültig."
        case .failed, .none: return "Die Datei konnte nicht gespeichert werden."
        }
    }

    /// A size in kilobytes, rounded down, for the footer "120 KB von 200 KB".
    static func kilobytes(_ bytes: Int) -> String {
        "\(bytes / 1024) KB"
    }
}
