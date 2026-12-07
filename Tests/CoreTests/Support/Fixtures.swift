import Foundation
@testable import AgentMonitorCore

/// One line of a redacted Claude recording: `{"t": ms, "dir": "meta" | "in" | "out" | "err", "line": ...}`.
struct FixtureRecord: Sendable, Hashable {
    let t: Int64
    let dir: String
    let line: JSONValue
}

enum FixtureError: Error, Equatable {
    /// A line is not valid JSON, or lacks `t`, `dir` or `line`, or has an unknown `dir`. `line` is 1-based.
    case malformedRecord(file: String, line: Int)
}

/// Loader for the redacted Claude recordings in `Tests/Fixtures/claude`, located via `#filePath`.
enum ClaudeFixture {
    static let scenarioNames = [
        "ask_user", "cancel", "error_kill", "error_model", "file_edit", "permission_allow", "permission_deny",
        "resume_1", "resume_2", "text", "thinking", "todo", "tool_result", "turn_end",
        "append_prompt", "set_model", "file_write",
    ]

    static let directories = ["meta", "in", "out", "err"]

    /// `Tests/CoreTests/Support/Fixtures.swift` -> `Tests/Fixtures/claude`.
    static let directory: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Support
        .deletingLastPathComponent()  // CoreTests
        .deletingLastPathComponent()  // Tests
        .appending(path: "Fixtures/claude", directoryHint: .isDirectory)

    /// All records of `<name>.ndjson`, in file order. Throws if the file is unreadable or a line is malformed.
    static func load(_ name: String, from directory: URL = ClaudeFixture.directory) throws -> [FixtureRecord] {
        let file = "\(name).ndjson"
        let text = try String(contentsOf: directory.appending(path: file), encoding: .utf8)
        return try text.split(separator: "\n", omittingEmptySubsequences: true).enumerated().map { index, row in
            let value = try JSONValue(parsing: Data(row.utf8))
            guard let t = value["t"]?.int64Value,
                  let dir = value["dir"]?.stringValue, directories.contains(dir),
                  let line = value["line"]
            else {
                throw FixtureError.malformedRecord(file: file, line: index + 1)
            }
            return FixtureRecord(t: t, dir: dir, line: line)
        }
    }

    /// The `line` values of all `out` records (what Claude wrote to stdout), in file order.
    static func outLines(_ name: String) throws -> [JSONValue] {
        try load(name).filter { $0.dir == "out" }.map(\.line)
    }

    /// The JSON-object lines of a scenario, all directions, in file order. String lines (stderr) are skipped.
    static func events(_ name: String) throws -> [JSONValue] {
        try load(name).map(\.line).filter { $0.objectValue != nil }
    }

    /// The object lines of every scenario, each paired with its scenario name.
    static func allEvents() throws -> [(scenario: String, event: JSONValue)] {
        try scenarioNames.flatMap { name in
            try events(name).map { (scenario: name, event: $0) }
        }
    }

    /// The content blocks of an assistant event. Empty for any other event.
    static func blocks(_ event: JSONValue) -> [JSONValue] {
        event["message"]?["content"]?.arrayValue ?? []
    }

    /// The ids of all `tool_use` blocks that the assistant sent in these events.
    static func toolUseIds(in events: [JSONValue]) -> [String] {
        events
            .filter { $0["type"]?.stringValue == "assistant" }
            .flatMap(blocks)
            .filter { $0["type"]?.stringValue == "tool_use" }
            .compactMap { $0["id"]?.stringValue }
    }
}
