import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("AgentKind")
struct AgentKindTests {
    @Test("rawValues are stable because they are persisted (D6)")
    func rawValuesAreStable() {
        #expect(AgentKind.allCases.map(\.rawValue) == ["claude", "agy"])
    }

    @Test("Codable round trip yields the same value and stores the rawValue")
    func codableRoundTrip() throws {
        let data = try JSONEncoder().encode(AgentKind.allCases)
        #expect(String(decoding: data, as: UTF8.self) == #"["claude","agy"]"#)
        #expect(try JSONDecoder().decode([AgentKind].self, from: data) == AgentKind.allCases)
    }

    @Test("Unknown rawValue throws DecodingError")
    func unknownRawValueThrows() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AgentKind.self, from: Data(#""codex""#.utf8))
        }
    }
}
