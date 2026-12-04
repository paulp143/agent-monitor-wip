import Foundation

/// One line of a diff.
public enum DiffLine: Sendable, Hashable {
    case same(String), removed(String), added(String)
}

/// Line diff for the edit view of a tool call (LCS). Inputs above `maximumLines` lines are not compared:
/// the old text is shown as removed and the new text as added.
public enum LineDiff {
    public static let maximumLines = 2000

    /// The diff from `old` to `new`. A nil `old` (a new file) gives every line as added. Where lines were replaced,
    /// the removed line comes before the added one.
    public static func lines(old: String?, new: String) -> [DiffLine] {
        let newLines = splitLines(new)
        guard let old else {
            return newLines.map { DiffLine.added($0) }
        }
        let oldLines = splitLines(old)
        guard oldLines.count <= maximumLines, newLines.count <= maximumLines else {
            return oldLines.map { DiffLine.removed($0) } + newLines.map { DiffLine.added($0) }
        }

        // lcs[i * width + j]: length of the longest common subsequence of oldLines[i...] and newLines[j...].
        let width = newLines.count + 1
        var lcs = [Int](repeating: 0, count: (oldLines.count + 1) * width)
        for i in stride(from: oldLines.count - 1, through: 0, by: -1) {
            for j in stride(from: newLines.count - 1, through: 0, by: -1) {
                lcs[i * width + j] = oldLines[i] == newLines[j]
                    ? lcs[(i + 1) * width + j + 1] + 1
                    : max(lcs[(i + 1) * width + j], lcs[i * width + j + 1])
            }
        }

        var result: [DiffLine] = []
        var i = 0
        var j = 0
        while i < oldLines.count || j < newLines.count {
            if i < oldLines.count, j < newLines.count, oldLines[i] == newLines[j] {
                result.append(.same(oldLines[i]))
                i += 1
                j += 1
            } else if j == newLines.count || (i < oldLines.count && lcs[(i + 1) * width + j] >= lcs[i * width + j + 1]) {
                result.append(.removed(oldLines[i]))
                i += 1
            } else {
                result.append(.added(newLines[j]))
                j += 1
            }
        }
        return result
    }

    private static func splitLines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
    }
}
