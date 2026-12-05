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
    /// Paths under `specialPrefixes` are reported as protected too: `realpath(3)` returns them unchanged, so the
    /// protected folder behind them cannot be recognized, and the project is refused.
    public static func isProtected(_ path: String, home: String) -> Bool {
        let canonicalPath = canonical(path)
        if specialPrefixes.contains(where: { canonicalPath == $0 || canonicalPath.hasPrefix($0 + "/") }) {
            return true
        }
        let rootComponents = roots(home: home).map { URL(filePath: $0, directoryHint: .isDirectory).pathComponents }
        // realpath(3) keeps the data volume prefix, so `/System/Volumes/Data/Users/x` must also match `/Users/x`.
        return [canonicalPath, withoutDataVolume(canonicalPath)].contains { candidate in
            let components = URL(filePath: candidate, directoryHint: .isDirectory).pathComponents
            return rootComponents.contains { components.starts(with: $0) }
        }
    }

    /// macOS special prefixes that `realpath(3)` does not resolve: `/.nofollow/`, `/.resolve/` and `/.vol/`.
    private static let specialPrefixes = ["/.nofollow", "/.resolve", "/.vol"]

    private static let dataVolumePrefix = "/System/Volumes/Data"

    /// `path` without the `/System/Volumes/Data` prefix, which names the same folders as the paths without it.
    private static func withoutDataVolume(_ path: String) -> String {
        guard path == dataVolumePrefix || path.hasPrefix(dataVolumePrefix + "/") else { return path }
        let rest = path.dropFirst(dataVolumePrefix.count)
        return rest.isEmpty ? "/" : String(rest)
    }

    /// The canonical path of the project rules (D10): `realpath(3)` if the path exists, otherwise lexical.
    private static func canonical(_ path: String) -> String {
        Project(directory: URL(filePath: path, directoryHint: .isDirectory)).path
    }
}
