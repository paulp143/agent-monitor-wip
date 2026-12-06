import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ClaudeInput")
struct ClaudeInputTests {
    /// The `in` lines (what the harness wrote to stdin) of a recording, in file order.
    private func inLines(_ scenario: String) throws -> [JSONValue] {
        try ClaudeFixture.load(scenario).filter { $0.dir == "in" }.map(\.line)
    }

    /// Parses an encoded line back to a value, so that the comparison is about content and not about key order.
    private func parsed(_ line: String) throws -> JSONValue {
        try JSONValue(parsing: Data(line.utf8))
    }

    /// The `control_request` of `can_use_tool` in the recording's stdout.
    private func permissionRequest(_ scenario: String) throws -> JSONValue {
        try #require(ClaudeFixture.events(scenario).first {
            $0["type"]?.stringValue == "control_request" && $0["request"]?["subtype"]?.stringValue == "can_use_tool"
        })
    }

    @Test("allow, deny, answer and interrupt lines equal the fixture in lines")
    func controlLinesEqualFixtures() throws {
        // allow: the original input comes back as updatedInput.
        let allowIn = try #require(try inLines("permission_allow").last)
        let allowRequest = try permissionRequest("permission_allow")
        let allowId = try #require(allowIn["response"]?["request_id"]?.stringValue)
        let allowLine = try ClaudeInput.controlResponse(
            requestId: allowId,
            decision: .allow(updatedInput: nil),
            originalInput: try #require(allowRequest["request"]?["input"])
        ).line()
        #expect(try parsed(allowLine) == allowIn)

        // deny: behavior deny with the message.
        let denyIn = try #require(try inLines("permission_deny").last)
        let denyId = try #require(denyIn["response"]?["request_id"]?.stringValue)
        let denyMessage = try #require(denyIn["response"]?["response"]?["message"]?.stringValue)
        let denyLine = try ClaudeInput.controlResponse(
            requestId: denyId,
            decision: .deny(message: denyMessage),
            originalInput: try #require(try permissionRequest("permission_deny")["request"]?["input"])
        ).line()
        #expect(try parsed(denyLine) == denyIn)

        // answer: original input plus updatedInput.answers.
        let askIn = try #require(try inLines("ask_user").last)
        let askRequest = try #require(ClaudeFixture.events("ask_user").first {
            $0["request"]?["tool_name"]?.stringValue == "AskUserQuestion"
        })
        let askId = try #require(askIn["response"]?["request_id"]?.stringValue)
        let answersObject = try #require(askIn["response"]?["response"]?["updatedInput"]?["answers"]?.objectValue)
        let answers = answersObject.compactMapValues { $0.stringValue }
        #expect(answers.count == answersObject.count)
        let askLine = try ClaudeInput.controlResponse(
            requestId: askId,
            decision: .answer(answers),
            originalInput: try #require(askRequest["request"]?["input"])
        ).line()
        #expect(try parsed(askLine) == askIn)

        // interrupt: the request id is taken from the recording.
        let cancelIn = try #require(try inLines("cancel").last)
        let interruptId = try #require(cancelIn["request_id"]?.stringValue)
        let interruptLine = try ClaudeInput.interrupt(requestId: interruptId).line()
        #expect(try parsed(interruptLine) == cancelIn)
    }

    @Test("a user message equals resume_1's in line")
    func userMessageEqualsFixture() throws {
        let fixtureIn = try #require(try inLines("resume_1").first)
        let text = try #require(fixtureIn["message"]?["content"]?[0]?["text"]?.stringValue)
        let line = try ClaudeInput.userMessage(text).line()
        #expect(try parsed(line) == fixtureIn)
    }

    @Test("no line contains \\n, even when the text does")
    func noLineContainsNewline() throws {
        let inputs: [ClaudeInput] = [
            .userMessage("first line\nsecond line\r\nthird"),
            .controlResponse(requestId: "r\n1", decision: .deny(message: "a\nb"), originalInput: .object([:])),
            .interrupt(requestId: "i\n2"),
        ]
        for input in inputs {
            let line = try input.line()
            #expect(!line.utf8.contains(0x0A))
        }
    }

    @Test("setModel line shape")
    func setModelLineShape() throws {
        let line = try ClaudeInput.setModel(requestId: "amw-model-1", model: "sonnet").line()
        let expected = JSONValue.object([
            "type": .string("control_request"),
            "request_id": .string("amw-model-1"),
            "request": .object(["subtype": .string("set_model"), "model": .string("sonnet")]),
        ])
        #expect(try JSONValue(parsing: Data(line.utf8)) == expected)
    }
}
