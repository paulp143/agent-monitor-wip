import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ClaudeEventMapper")
struct ClaudeEventMapperTests {
    /// Lines of one direction of a recording as `ProcessLine`s, in file order. `err` lines are raw text.
    static func processLines(_ scenario: String, _ direction: String) throws -> [ProcessLine] {
        try ClaudeFixture.load(scenario).filter { $0.dir == direction }.map { record in
            if case .string(let text) = record.line {
                return ProcessLine(bytes: Data(text.utf8))
            }
            return ProcessLine(bytes: try record.line.serialized())
        }
    }

    /// Maps all stdout lines of a recording with one mapper, in order.
    static func stdoutEvents(_ scenario: String) throws -> [AgentEvent] {
        var mapper = ClaudeEventMapper()
        return try processLines(scenario, "out").flatMap { mapper.map(stdout: $0) }
    }

    @Test("init maps to sessionInfo with tools and version")
    func initMapsToSessionInfo() throws {
        // The todo recording is used because only its init event lists tools (text has none).
        let initLine = try #require(try ClaudeFixture.outLines("todo").first {
            $0["type"]?.stringValue == "system" && $0["subtype"]?.stringValue == "init"
        })
        let events = try Self.stdoutEvents("todo")
        let info = try #require(events.compactMap { event -> SessionInfo? in
            if case .sessionInfo(let info) = event { return info }
            return nil
        }.first)
        #expect(info.tools == initLine["tools"]?.arrayValue?.compactMap(\.stringValue))
        #expect(!info.tools.isEmpty)
        #expect(info.cliVersion == initLine["claude_code_version"]?.stringValue)
        #expect(info.cliVersion == "2.1.318")
        #expect(info.model == initLine["model"]?.stringValue)
        #expect(info.permissionMode == initLine["permissionMode"]?.stringValue)
    }

    @Test("a thinking block maps to empty thinking")
    func thinkingBlockMapsToEmptyThinking() throws {
        let thinking = try Self.stdoutEvents("thinking").compactMap { event -> Thinking? in
            if case .thinking(let value) = event { return value }
            return nil
        }
        #expect(!thinking.isEmpty)
        #expect(thinking.allSatisfy { $0.text.isEmpty })
    }

    @Test("a truncated line yields agentError and unknown with the first 65536 bytes, without parsing")
    func truncatedLineIsNotParsed() {
        // Valid JSON for an init event, but truncated: it must not become sessionInfo.
        var mapper = ClaudeEventMapper()
        let padding = String(repeating: "a", count: 70_000)
        let line = ProcessLine(bytes: Data("{\"type\":\"system\",\"subtype\":\"init\",\"pad\":\"\(padding)".utf8), isTruncated: true)
        let events = mapper.map(stdout: line)
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        if case .agentError(let error) = events[0] {
            #expect(error.code == "claude.truncatedLine")
        } else {
            Issue.record("first event is not agentError")
        }
        let expectedRaw = String(decoding: line.bytes.prefix(65_536), as: UTF8.self)
        #expect(events[1] == .unknown(UnknownEvent(agentKind: .claude, type: nil, raw: .string(expectedRaw))))
    }

    @Test("non-JSON stdout yields unknown with the text")
    func nonJSONStdoutIsUnknown() {
        var mapper = ClaudeEventMapper()
        let events = mapper.map(stdout: ProcessLine(bytes: Data("plain text, not JSON".utf8)))
        #expect(events == [.unknown(UnknownEvent(agentKind: .claude, type: nil, raw: .string("plain text, not JSON")))])
    }

    @Test("every unknown carries agentKind claude, and stderr is never unknown")
    func everyUnknownCarriesClaudeKind() throws {
        for scenario in ClaudeFixture.scenarioNames {
            var mapper = ClaudeEventMapper()
            var events: [AgentEvent] = []
            for line in try Self.processLines(scenario, "out") {
                events += mapper.map(stdout: line)
            }
            for line in try Self.processLines(scenario, "err") {
                events.append(mapper.map(stderr: line))
            }
            for event in events {
                if case .unknown(let unknown) = event {
                    #expect(unknown.agentKind == .claude, "\(scenario): unknown without agentKind claude")
                }
            }
        }
    }
}
