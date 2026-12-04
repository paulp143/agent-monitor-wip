import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("SessionStatus")
struct SessionStatusTests {
    private func json(_ status: SessionStatus) throws -> String {
        let data = try PersistenceCoding.makeEncoder().encode(status)
        return try #require(String(data: data, encoding: .utf8))
    }

    private func decode(_ text: String) throws -> SessionStatus {
        try PersistenceCoding.makeDecoder().decode(SessionStatus.self, from: Data(text.utf8))
    }

    @Test("plain states have a golden form")
    func plainStatesGolden() throws {
        #expect(try json(.starting) == "{\"state\":\"starting\"}")
        #expect(try json(.running) == "{\"state\":\"running\"}")
        #expect(try json(.idle) == "{\"state\":\"idle\"}")
        #expect(try json(.stopping) == "{\"state\":\"stopping\"}")
        #expect(try json(.stopped) == "{\"state\":\"stopped\"}")
    }

    @Test("needsYou carries its reason")
    func needsYouGolden() throws {
        #expect(try json(.needsYou(.permission)) == "{\"reason\":\"permission\",\"state\":\"needsYou\"}")
    }

    @Test("every state and reason round trips")
    func everyStateRoundTrips() throws {
        let states: [SessionStatus] = [.starting, .running, .idle, .stopping, .stopped]
            + NeedsYouReason.allCases.map { SessionStatus.needsYou($0) }
        for status in states {
            #expect(try decode(try json(status)) == status)
        }
    }

    @Test("the reason names are pinned")
    func reasonNames() {
        #expect(NeedsYouReason.allCases.map(\.rawValue) == ["permission", "question", "turnEnded", "crashed", "error"])
    }

    @Test("an unknown state decodes to stopped, so newer metadata does not hide a session")
    func unknownStateIsStopped() throws {
        #expect(try decode("{\"state\":\"hibernating\"}") == .stopped)
    }

    @Test("an unknown needsYou reason decodes to stopped")
    func unknownReasonIsStopped() throws {
        #expect(try decode("{\"state\":\"needsYou\",\"reason\":\"x\"}") == .stopped)
    }

    @Test("needsYouReason is set only for needsYou")
    func needsYouReasonProperty() {
        #expect(SessionStatus.needsYou(.crashed).needsYouReason == .crashed)
        #expect(SessionStatus.running.needsYouReason == nil)
    }
}
