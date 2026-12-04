import Foundation

/// Folders that macOS protects with TCC (Q6). A project there would make the app's child processes trigger a
/// Files-and-Folders prompt, and the app holds no TCC grants (D11), so such projects are refused.
public enum ProtectedLocations {
    /// `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Library/Mobile Documents` (iCloud Drive) and `/Volumes`,
    /// each canonicalized with `realpath(3)` when it exists (D10).
    public static func roots(home: String) -> [String] {
        let homeRoots = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents"].map { home + "/" + $0 }
        return (homeRoots + ["/Volumes"]).map(canonical)
    }

    /// True if `path` lies in one of the `roots(home:)`. `path` is canonicalized first, so a symlink into a protected
    /// folder is protected too. The comparison is by path component: `~/Desktopfoo` is not in `~/Desktop`.
    public static func isProtected(_ path: String, home: String) -> Bool {
        let components = URL(filePath: canonical(path), directoryHint: .isDirectory).pathComponents
        return roots(home: home).contains { root in
            components.starts(with: URL(filePath: root, directoryHint: .isDirectory).pathComponents)
        }
    }

    /// The canonical path of the project rules (D10): `realpath(3)` if the path exists, otherwise lexical.
    private static func canonical(_ path: String) -> String {
        Project(directory: URL(filePath: path, directoryHint: .isDirectory)).path
    }
}
