import Testing
@testable import AgentMonitorCore

@Suite("ClaudeToolEdits")
struct ClaudeToolEditsTests {
    @Test("Edit input from file_edit yields one replacement")
    func editInputYieldsOneReplacement() throws {
        let events = try ClaudeFixture.events("file_edit")
        let edit = try #require(events.flatMap(ClaudeFixture.blocks).first { $0["name"]?.stringValue == "Edit" })
        let input = try #require(edit["input"])
        let edits = ClaudeToolEdits.edits(toolName: "Edit", input: input)
        #expect(edits.count == 1)
        let fileEdit = try #require(edits.first)
        #expect(fileEdit.path == input["file_path"]?.stringValue)
        #expect(fileEdit.replacements == [
            TextReplacement(oldText: input["old_string"]?.stringValue, newText: try #require(input["new_string"]?.stringValue)),
        ])
    }

    @Test("Read yields no edits")
    func readYieldsNoEdits() {
        let input: JSONValue = ["file_path": "/tmp/example.txt"]
        #expect(ClaudeToolEdits.edits(toolName: "Read", input: input).isEmpty)
    }

    @Test("Write and MultiEdit yield no edits until a recording exists (OPEN-1)")
    func writeAndMultiEditYieldNoEdits() {
        let write: JSONValue = ["file_path": "/tmp/example.txt", "content": "new text"]
        let multiEdit: JSONValue = [
            "file_path": "/tmp/example.txt",
            "edits": [["old_string": "a", "new_string": "b"]],
        ]
        #expect(ClaudeToolEdits.edits(toolName: "Write", input: write).isEmpty)
        #expect(ClaudeToolEdits.edits(toolName: "MultiEdit", input: multiEdit).isEmpty)
    }
}
