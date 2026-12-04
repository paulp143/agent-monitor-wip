import Foundation

/// Derives the proposed file edits of a Claude tool call from its input.
enum ClaudeToolEdits {
    /// Edit only (OPEN-1): `file_path`, `old_string`, `new_string` give one replacement. Write and MultiEdit
    /// give no edits until a recording shows their input shape. Every other tool gives no edits.
    static func edits(toolName: String, input: JSONValue) -> [FileEdit] {
        guard toolName == "Edit",
              let path = input["file_path"]?.stringValue,
              let oldText = input["old_string"]?.stringValue,
              let newText = input["new_string"]?.stringValue
        else { return [] }
        return [FileEdit(path: path, replacements: [TextReplacement(oldText: oldText, newText: newText)])]
    }
}
