import Foundation

/// Ein Projekt ist das Arbeitsverzeichnis eines Agents (D4).
///
/// Zwei Projekte sind gleich, wenn ihr normalisierter Pfad gleich ist.
/// Der Anzeigename ist der Ordnername.
public struct Project: Hashable, Identifiable, Sendable {
    /// Normalisierter absoluter Pfad des Arbeitsverzeichnisses, ohne abschließenden Schrägstrich.
    public let path: String

    /// Legt ein Projekt aus der URL des Arbeitsverzeichnisses an.
    /// - Parameter directory: Datei-URL des Arbeitsverzeichnisses.
    public init(directory: URL) {
        var normalized = directory.standardizedFileURL.path(percentEncoded: false)
        while normalized.count > 1, normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        self.path = normalized
    }

    /// Stabile Identität des Projekts: der normalisierte Pfad.
    public var id: String { path }

    /// Datei-URL des Arbeitsverzeichnisses.
    public var directory: URL { URL(filePath: path, directoryHint: .isDirectory) }

    /// Anzeigename: der letzte Pfadbestandteil (Ordnername).
    public var displayName: String { directory.lastPathComponent }
}
