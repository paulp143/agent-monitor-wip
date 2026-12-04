import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("Claude fixtures")
struct ClaudeFixtureTests {
    @Test("the folder holds exactly the fourteen scenario files")
    func scenarioFilesAreComplete() throws {
        #expect(ClaudeFixture.scenarioNames.count == 14)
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

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(
            path: "claude-fixture-tests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
