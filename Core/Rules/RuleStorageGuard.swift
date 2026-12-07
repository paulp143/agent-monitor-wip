import Darwin
import Foundation

/// Names of the rule storage (B2): a request that names the storage root or a rule file always asks, whatever a rule
/// says, so an agent cannot rewrite its own rules. A pure value; no I/O after `init`.
public struct RuleStorageGuard: Sendable, Hashable {
    /// Lowercased forms of the storage root: lexical, canonical, data volume, `/private` and `~` forms.
    let rootForms: [String]
    /// Lowercased last component of the storage root (`agent-monitor-whip`). Empty disables the component check.
    let rootName: String
    static let fileNames = [RuleFile.rulesFileName, RuleFile.blocklistFileName, AppSettingsFile.fileName]

    public init(storageRoot: URL, home: String) {
        let lexical = Self.withoutTrailingSlash(storageRoot.standardizedFileURL.path(percentEncoded: false))
        let canonical = Self.withoutTrailingSlash(Project(directory: storageRoot).path)
        var forms: [String] = []
        func add(_ form: String) {
            let lowered = form.lowercased()
            if !lowered.isEmpty, !forms.contains(lowered) { forms.append(lowered) }
        }
        for base in [lexical, canonical] {
            add(base)
            add(ProtectedLocations.withoutDataVolume(base))
            add("/System/Volumes/Data" + base)
        }
        // realpath(3) and the system temporary folders use /private, the names without it are the same folders.
        for form in forms {
            for prefix in ["/private/var/", "/private/tmp/", "/private/etc/"] where form.hasPrefix(prefix) {
                add(String(form.dropFirst("/private".count)))
            }
            for prefix in ["/var/", "/tmp/", "/etc/"] where form.hasPrefix(prefix) {
                add("/private" + form)
            }
        }
        // The home folder, as a `~` form.
        let homes = [Self.withoutTrailingSlash(home), Project(directory: URL(filePath: home, directoryHint: .isDirectory)).path]
            .map { $0.lowercased() }
        for homeForm in homes where !homeForm.isEmpty {
            for form in forms where form.hasPrefix(homeForm + "/") {
                add("~" + form.dropFirst(homeForm.count))
            }
        }
        self.rootForms = forms
        self.rootName = URL(filePath: lexical).lastPathComponent.lowercased()
    }

    /// True if `text` (a Bash command or a file path) names the storage root or a rule file.
    public func names(_ text: String) -> Bool {
        let lower = text.lowercased().filter { $0 != "'" && $0 != "\"" }
        if rootForms.contains(where: { lower.contains($0) }) { return true }
        for word in CommandWords.split(lower) {
            for part in CommandWords.pathParts(word) {
                let components = part.split(separator: "/", omittingEmptySubsequences: true)
                if !rootName.isEmpty, components.contains(where: { String($0) == rootName }) { return true }
                guard let basename = components.last.map(String.init) else { continue }
                if Self.fileNames.contains(basename) { return true }
                if basename.contains(where: { "*?[".contains($0) }),
                   Self.fileNames.contains(where: { fnmatch(basename, $0, 0) == 0 }) {
                    return true
                }
            }
        }
        return false
    }

    private static func withoutTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1, result.hasSuffix("/") { result.removeLast() }
        return result
    }
}
