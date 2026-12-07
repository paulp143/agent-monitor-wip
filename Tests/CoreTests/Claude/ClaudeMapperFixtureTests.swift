import Foundation
import Testing
@testable import AgentMonitorCore

/// Characterization tests: every recording goes through the mapper in file order. Written after the mapper
/// (T7 to T9), so green on the first run is expected. A failure here is a mapper bug.
@Suite("ClaudeEventMapper over the recordings", .timeLimit(.minutes(1)))
struct ClaudeMapperFixtureTests {
    /// Event kinds per recording, in file order. stdout and stderr interleave as recorded.
    static let expectedKinds: [String: [String]] = [
        "append_prompt": ["sessionInfo", "assistantText", "rateLimit", "turnEnded"],
        "ask_user": ["sessionInfo", "toolCall", "question", "rateLimit", "toolResult", "assistantText", "turnEnded"],
        "cancel": [
            "sessionInfo", "unknown", "unknown", "unknown", "unknown", "unknown", "assistantText",
            "userMessage", "unknown", "unknown", "unknown", "turnEnded",
        ],
        "error_kill": ["sessionInfo", "toolCall", "toolResult", "rateLimit", "assistantText", "turnEnded"],
        "error_model": ["sessionInfo", "stderr", "assistantText", "agentError", "turnEnded"],
        "file_edit": [
            "sessionInfo", "thinking", "toolCall", "rateLimit", "toolResult", "toolCall", "toolResult",
            "assistantText", "turnEnded",
        ],
        "permission_allow": ["sessionInfo", "toolCall", "permissionRequest", "rateLimit", "toolResult", "assistantText", "turnEnded"],
        "permission_deny": ["sessionInfo", "toolCall", "permissionRequest", "rateLimit", "toolResult", "assistantText", "turnEnded"],
        "file_write": ["sessionInfo", "toolCall", "permissionRequest", "rateLimit", "toolResult", "assistantText", "turnEnded"],
        "resume_1": ["sessionInfo", "assistantText", "rateLimit", "turnEnded"],
        "resume_2": ["sessionInfo", "assistantText", "rateLimit", "turnEnded"],
        "set_model": ["unknown", "unknown", "sessionInfo", "assistantText", "turnEnded"],
        "text": ["sessionInfo", "assistantText", "rateLimit", "turnEnded"],
        "thinking": ["sessionInfo", "unknown", "unknown", "thinking", "assistantText", "rateLimit", "turnEnded"],
        "todo": [
            "sessionInfo", "unknown", "unknown", "unknown", "thinking", "toolCall", "toolResult", "rateLimit",
            "unknown", "unknown", "thinking", "toolCall", "toolResult", "assistantText", "turnEnded",
        ],
        "tool_result": ["sessionInfo", "toolCall", "rateLimit", "toolResult", "assistantText", "turnEnded"],
        "turn_end": [
            "sessionInfo", "assistantText", "rateLimit", "turnEnded", "sessionInfo", "assistantText", "turnEnded",
        ],
    ]

    /// Types that may map to unknown in the recordings. Anything else is a gap in the mapping.
    /// `user` is the replayed `/model` switch (string content, set_model recording).
    static let allowedUnknownTypes: Set<String> = [
        "system/status", "system/thinking_tokens", "stream_event", "control_response", "user",
    ]

    /// Maps one recording in file order. The `in` lines drive the same flags the session sets: an interrupt
    /// request, and a user prompt that clears it.
    static func map(_ scenario: String) throws -> [AgentEvent] {
        var mapper = ClaudeEventMapper()
        var events: [AgentEvent] = []
        for record in try ClaudeFixture.load(scenario) {
            switch record.dir {
            case "in":
                if record.line["request"]?["subtype"]?.stringValue == "interrupt" {
                    mapper.noteInterruptRequested()
                } else if record.line["type"]?.stringValue == "user" {
                    mapper.noteUserPrompt()
                }
            case "out":
                events += mapper.map(stdout: ProcessLine(bytes: try record.line.serialized()))
            case "err":
                if let text = record.line.stringValue {
                    events.append(mapper.map(stderr: ProcessLine(bytes: Data(text.utf8))))
                }
            default:
                break
            }
        }
        return events
    }

    @Test("the event kinds match the expected sequence", arguments: ClaudeFixture.scenarioNames)
    func eventKindsMatchExpectedSequence(scenario: String) throws {
        let expected = try #require(Self.expectedKinds[scenario])
        #expect(try Self.map(scenario).map(\.kind) == expected)
    }

    @Test("the golden table covers exactly the seventeen recordings")
    func goldenTableIsComplete() {
        #expect(Set(Self.expectedKinds.keys) == Set(ClaudeFixture.scenarioNames))
    }

    @Test("only system/status, system/thinking_tokens, stream_event and control_response map to unknown", arguments: ClaudeFixture.scenarioNames)
    func onlyKnownTypesAreUnknown(scenario: String) throws {
        for event in try Self.map(scenario) {
            guard case .unknown(let unknown) = event else { continue }
            let type = try #require(unknown.type, "\(scenario): unknown without a type")
            #expect(Self.allowedUnknownTypes.contains(type), "\(scenario): unmapped type \(type)")
        }
    }

    @Test("every out and err line yields at least one event", arguments: ClaudeFixture.scenarioNames)
    func everyLineYieldsAnEvent(scenario: String) throws {
        var mapper = ClaudeEventMapper()
        for record in try ClaudeFixture.load(scenario) {
            switch record.dir {
            case "out":
                let events = mapper.map(stdout: ProcessLine(bytes: try record.line.serialized()))
                #expect(!events.isEmpty, "\(scenario): an out line gave no event")
            case "err":
                // Every stderr line is one event; the mapper never drops it.
                _ = mapper.map(stderr: ProcessLine(bytes: Data((record.line.stringValue ?? "").utf8)))
            default:
                break
            }
        }
    }
}
