import Foundation
import Testing
@testable import AgentMonitorCore

/// Golden JSON per payload. Keys are sorted and nil optionals are omitted, so these strings pin the persisted form.
@Suite("Payload coding: conversation")
struct PayloadCodingTests {
    private func json<T: Encodable>(_ value: T) throws -> String {
        let data = try PersistenceCoding.makeEncoder().encode(value)
        return try #require(String(data: data, encoding: .utf8))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        try PersistenceCoding.makeDecoder().decode(type, from: Data(text.utf8))
    }

    @Test("SessionInfo keeps its golden form and omits nil fields")
    func sessionInfoGolden() throws {
        let info = SessionInfo(sessionId: "s1", model: "m", tools: ["Bash"])
        #expect(try json(info) == "{\"model\":\"m\",\"sessionId\":\"s1\",\"tools\":[\"Bash\"]}")
    }

    @Test("UserMessage keeps the synthetic flag")
    func userMessageGolden() throws {
        #expect(try json(UserMessage(text: "hi")) == "{\"isSynthetic\":false,\"text\":\"hi\"}")
        #expect(try json(UserMessage(text: "[interrupt]", isSynthetic: true)) == "{\"isSynthetic\":true,\"text\":\"[interrupt]\"}")
    }

    @Test("AssistantText and Thinking may carry empty text")
    func textGolden() throws {
        #expect(try json(AssistantText(text: "a", messageId: "m1")) == "{\"messageId\":\"m1\",\"text\":\"a\"}")
        #expect(try json(Thinking(text: "")) == "{\"text\":\"\"}")
    }

    @Test("FileEdit omits oldText when it is nil (new file)")
    func fileEditGolden() throws {
        let edit = FileEdit(path: "/p", replacements: [TextReplacement(oldText: nil, newText: "n")])
        #expect(try json(edit) == "{\"path\":\"/p\",\"replacements\":[{\"newText\":\"n\"}]}")
    }

    @Test("ToolCall stores its input as JSONValue and always writes edits")
    func toolCallGolden() throws {
        let call = ToolCall(id: "t1", name: "Read", input: ["file_path": "/p"])
        #expect(try json(call) == "{\"edits\":[],\"id\":\"t1\",\"input\":{\"file_path\":\"/p\"},\"name\":\"Read\"}")
    }

    @Test("ToolResult keeps content as delivered")
    func toolResultGolden() throws {
        let result = ToolResult(toolCallId: "t1", content: "ok", isError: false)
        #expect(try json(result) == "{\"content\":\"ok\",\"isError\":false,\"toolCallId\":\"t1\"}")
    }

    @Test("ToolResult.text joins text blocks and returns nil without text blocks")
    func toolResultText() {
        #expect(ToolResult(toolCallId: "t", content: "plain", isError: false).text == "plain")
        let blocks: JSONValue = [
            ["type": "text", "text": "a"],
            ["type": "text", "text": "b"],
        ]
        #expect(ToolResult(toolCallId: "t", content: blocks, isError: false).text == "a\nb")
        let references: JSONValue = [["type": "tool_reference", "tool_name": "X"]]
        #expect(ToolResult(toolCallId: "t", content: references, isError: false).text == nil)
        #expect(ToolResult(toolCallId: "t", content: 3, isError: false).text == nil)
    }

    @Test("an unknown plan status survives a round trip")
    func unknownPlanStatusRoundTrip() throws {
        let decoded = try decode(PlanEntryStatus.self, "\"blocked\"")
        #expect(decoded.rawValue == "blocked")
        #expect(try json(decoded) == "\"blocked\"")
    }

    @Test("Plan golden form")
    func planGolden() throws {
        let plan = Plan(entries: [PlanEntry(content: "c", status: .inProgress)])
        #expect(try json(plan) == "{\"entries\":[{\"content\":\"c\",\"status\":\"inProgress\"}]}")
    }
}
