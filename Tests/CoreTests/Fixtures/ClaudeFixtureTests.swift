import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("Claude fixtures")
struct ClaudeFixtureTests {
    @Test("the folder holds exactly the seventeen scenario files")
    func scenarioFilesAreComplete() throws {
        #expect(ClaudeFixture.scenarioNames.count == 17)
        let names = try FileManager.default.contentsOfDirectory(atPath: ClaudeFixture.directory.path)
            .filter { $0.hasSuffix(".ndjson") }
            .map { String($0.dropLast(".ndjson".count)) }
        #expect(Set(names) == Set(ClaudeFixture.scenarioNames))
    }

    @Test("every record has a known direction", arguments: ClaudeFixture.scenarioNames)
    func directionIsKnown(scenario: String) throws {
        let records = try ClaudeFixture.load(scenario)
        #expect(!records.isEmpty)
        for record in records {
            #expect(["meta", "in", "out", "err"].contains(record.dir))
        }
    }

    @Test("stderr lines are strings, all other lines are JSON objects", arguments: ClaudeFixture.scenarioNames)
    func lineShapeMatchesDirection(scenario: String) throws {
        for record in try ClaudeFixture.load(scenario) {
            if record.dir == "err" {
                #expect(record.line.stringValue != nil)
            } else {
                #expect(record.line.objectValue != nil)
            }
        }
    }

    @Test("every line survives serialized and parsed again unchanged", arguments: ClaudeFixture.scenarioNames)
    func lineRoundTrip(scenario: String) throws {
        for (index, record) in try ClaudeFixture.load(scenario).enumerated() {
            let data = try record.line.serialized()
            #expect(!data.contains(0x0A), "\(scenario) record \(index + 1): serialized line contains a newline")
            let parsed = try JSONValue(parsing: data)
            #expect(parsed == record.line, "\(scenario) record \(index + 1) changed in the round trip")
        }
    }

    @Test("a record without line is rejected")
    func recordWithoutLineIsRejected() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("{\"t\":1,\"dir\":\"out\"}\n".utf8).write(to: directory.appending(path: "broken.ndjson"))
        #expect(throws: FixtureError.malformedRecord(file: "broken.ndjson", line: 1)) {
            try ClaudeFixture.load("broken", from: directory)
        }
    }

    @Test("an unknown direction is rejected")
    func unknownDirectionIsRejected() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("{\"t\":1,\"dir\":\"sideways\",\"line\":{}}\n".utf8).write(to: directory.appending(path: "broken.ndjson"))
        #expect(throws: FixtureError.malformedRecord(file: "broken.ndjson", line: 1)) {
            try ClaudeFixture.load("broken", from: directory)
        }
    }

    // MARK: Contract tests for S4 (structure only)
    //
    // They pin which field of a Claude recording carries what, and the field types. Redaction changes
    // timestamps, rate-limit values and IDs, so no test compares those values. Only the subtype and
    // is_error values that the S0 findings name are compared, because redaction does not touch them.

    @Test("can_use_tool requests carry tool name, input object, tool_use_id and suggestions",
          arguments: ["permission_allow", "permission_deny"])
    func permissionRequestFields(scenario: String) throws {
        let events = try ClaudeFixture.events(scenario)
        let request = try #require(events.first {
            $0["type"]?.stringValue == "control_request" && $0["request"]?["subtype"]?.stringValue == "can_use_tool"
        })
        let body = try #require(request["request"])
        #expect(isString(body["tool_name"]), "\(scenario): request.tool_name")
        #expect(body["input"]?.objectValue != nil, "\(scenario): request.input is an object")
        #expect(isArray(body["permission_suggestions"]), "\(scenario): request.permission_suggestions")
        // The request's tool_use_id must match a tool_use block of the same recording (IDs are pseudonymized consistently).
        let toolUseId = try #require(body["tool_use_id"]?.stringValue)
        #expect(ClaudeFixture.toolUseIds(in: events).contains(toolUseId), "\(scenario): tool_use_id has no tool_use")
        let response = try #require(events.first { $0["type"]?.stringValue == "control_response" })
        #expect(isString(response["response"]?["response"]?["behavior"]), "\(scenario): response.behavior")
    }

    @Test("AskUserQuestion is a can_use_tool request with questions, answered via updatedInput.answers")
    func askUserFields() throws {
        let events = try ClaudeFixture.events("ask_user")
        let request = try #require(events.first { $0["request"]?["tool_name"]?.stringValue == "AskUserQuestion" })
        let body = try #require(request["request"])
        #expect(body["subtype"]?.stringValue == "can_use_tool")
        #expect(isBool(body["requires_user_interaction"]), "request.requires_user_interaction")
        let question = try #require(body["input"]?["questions"]?[0])
        #expect(isString(question["question"]), "questions[0].question")
        #expect(isString(question["header"]), "questions[0].header")
        #expect(isBool(question["multiSelect"]), "questions[0].multiSelect")
        let options = try #require(question["options"]?.arrayValue)
        #expect(!options.isEmpty)
        #expect(options.allSatisfy { isString($0["label"]) }, "questions[0].options[].label")
        let response = try #require(events.first { $0["type"]?.stringValue == "control_response" })
        #expect(response["response"]?["response"]?["updatedInput"]?["answers"]?.objectValue != nil,
                "response.updatedInput.answers is an object")
    }

    @Test("every result event has is_error, subtype, duration_ms and usage")
    func resultFields() throws {
        let results = try ClaudeFixture.allEvents().filter { $0.event["type"]?.stringValue == "result" }
        #expect(!results.isEmpty)
        for (scenario, result) in results {
            #expect(isBool(result["is_error"]), "\(scenario): is_error")
            #expect(isString(result["subtype"]), "\(scenario): subtype")
            #expect(isInteger(result["duration_ms"]), "\(scenario): duration_ms")
            #expect(result["usage"]?.objectValue != nil, "\(scenario): usage")
        }
    }

    @Test("an error_model result has subtype success together with is_error true")
    func errorModelResult() throws {
        let result = try #require(ClaudeFixture.events("error_model").first { $0["type"]?.stringValue == "result" })
        #expect(result["subtype"]?.stringValue == "success")
        #expect(result["is_error"]?.boolValue == true)
    }

    @Test("a cancelled turn ends with error_during_execution and is_error true")
    func cancelResult() throws {
        let result = try #require(ClaudeFixture.events("cancel").first { $0["type"]?.stringValue == "result" })
        #expect(result["subtype"]?.stringValue == "error_during_execution")
        #expect(result["is_error"]?.boolValue == true)
        #expect(isString(result["terminal_reason"]), "terminal_reason")
    }

    @Test("Edit input has file_path, old_string and new_string, and its result has a structuredPatch array")
    func fileEditFields() throws {
        let events = try ClaudeFixture.events("file_edit")
        let edit = try #require(events.flatMap(ClaudeFixture.blocks).first { $0["name"]?.stringValue == "Edit" })
        let input = try #require(edit["input"])
        #expect(isString(input["file_path"]), "Edit input.file_path")
        #expect(isString(input["old_string"]), "Edit input.old_string")
        #expect(isString(input["new_string"]), "Edit input.new_string")
        let result = try #require(events.first { $0["tool_use_result"]?["structuredPatch"] != nil })
        #expect(isArray(result["tool_use_result"]?["structuredPatch"]), "tool_use_result.structuredPatch")
    }

    @Test("every assistant event carries exactly one content block")
    func assistantEventsHaveOneBlock() throws {
        let assistants = try ClaudeFixture.allEvents().filter { $0.event["type"]?.stringValue == "assistant" }
        #expect(!assistants.isEmpty)
        for (scenario, assistant) in assistants {
            #expect(ClaudeFixture.blocks(assistant).count == 1, "\(scenario): assistant event blocks")
        }
    }

    @Test("the todo recording's init event lists no todo tool (D9)")
    func todoInitHasNoTodoTool() throws {
        let initEvent = try #require(ClaudeFixture.events("todo").first {
            $0["type"]?.stringValue == "system" && $0["subtype"]?.stringValue == "init"
        })
        let tools = try #require(initEvent["tools"]?.arrayValue).compactMap(\.stringValue)
        #expect(!tools.isEmpty)
        #expect(!tools.contains("TodoWrite"))
        #expect(!tools.contains("TaskCreate"))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(
            path: "claude-fixture-tests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private func isString(_ value: JSONValue?) -> Bool { value?.stringValue != nil }
private func isBool(_ value: JSONValue?) -> Bool { value?.boolValue != nil }
private func isArray(_ value: JSONValue?) -> Bool { value?.arrayValue != nil }
private func isInteger(_ value: JSONValue?) -> Bool {
    if case .integer? = value { return true }
    return false
}
