import Foundation

/// Chooses which part of Claude's `tool_use_result` is kept as `ToolResult.details`.
enum ClaudeToolDetails {
    /// Tools whose structured result the UI can use. Read and all other tools give no details.
    static let keptTools: Set<String> = ["Edit", "MultiEdit", "Write", "AskUserQuestion", "Bash"]

    /// The object of `tool_use_result` for a kept tool. A string or array result gives `nil`
    /// (a string is an error copy of the content), and so does every other tool.
    static func select(toolName: String?, toolUseResult: JSONValue?) -> JSONValue? {
        guard let toolName, keptTools.contains(toolName), let toolUseResult, toolUseResult.objectValue != nil else {
            return nil
        }
        return toolUseResult
    }
}
