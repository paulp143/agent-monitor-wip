import Darwin
import Foundation

/// Turns the path of a Read or Edit request into a path relative to a project root, for the auto rules (S7 plan §4).
public protocol RulePathResolver: Sendable {
    /// The path relative to `root`, or nil if the request must ask: a relative path, a path outside `root` (including
    /// through a symlink), a `.` or `..` in the part that does not exist, or a dangling symlink in that part.
    /// `root` is a canonical project path (D10). The result keeps the case of the file system.
    func relativePath(_ filePath: String, root: String) -> String?
}

/// Resolves paths with `realpath(3)` on the deepest existing ancestor (D10). The missing tail is appended as it is,
/// but only if no tail component is `.` or `..` and the first tail component is absent per `lstat(2)`.
public struct RealpathResolver: RulePathResolver {
    public init() {}

    public func relativePath(_ filePath: String, root: String) -> String? {
        guard filePath.hasPrefix("/") else { return nil }
        let components = Self.components(of: filePath)
        // The deepest prefix that exists; `/` always does.
        var existingCount = components.count
        var resolved: [String]?
        while true {
            let candidate = "/" + components[..<existingCount].joined(separator: "/")
            if let physical = Self.physicalPath(candidate) {
                resolved = Self.components(of: physical)
                break
            }
            guard existingCount > 0 else { return nil }
            existingCount -= 1
        }
        guard var canonical = resolved else { return nil }
        let tail = Array(components[existingCount...])
        if !tail.isEmpty {
            guard !tail.contains(".") && !tail.contains("..") else { return nil }
            // A missing name must be absent; a dangling symlink is present for lstat and therefore asks.
            let first = "/" + (canonical + [tail[0]]).joined(separator: "/")
            var info = stat()
            guard lstat(first, &info) == -1, errno == ENOENT else { return nil }
            canonical += tail
        }
        let rootComponents = Self.components(of: root)
        guard canonical.count > rootComponents.count else { return nil }
        for (index, rootComponent) in rootComponents.enumerated()
        where canonical[index].lowercased() != rootComponent.lowercased() {
            return nil
        }
        return canonical[rootComponents.count...].joined(separator: "/")
    }

    /// The non-empty components of an absolute path. `.` and `..` stay in the list.
    private static func components(of path: String) -> [String] {
        path.split(separator: "/").map(String.init)
    }

    /// The physical path, or nil if `realpath(3)` fails. Without trailing slash.
    private static func physicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
