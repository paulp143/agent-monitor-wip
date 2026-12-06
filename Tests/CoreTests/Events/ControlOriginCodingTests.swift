import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("Payload coding: control origin", .timeLimit(.minutes(1)))
struct ControlOriginCodingTests {
    private func json<T: Encodable>(_ value: T) throws -> String {
        let data = try PersistenceCoding.makeEncoder().encode(value)
        return try #require(String(data: data, encoding: .utf8))
    }

    @Test("control is optional in userMessage")
    func controlOptional() throws {
        #expect(try json(UserMessage(text: "hi")) == "{\"isSynthetic\":false,\"text\":\"hi\"}")
        #expect(try json(UserMessage(text: "hi", control: ControlOrigin())) == "{\"control\":{},\"isSynthetic\":false,\"text\":\"hi\"}")
    }

    @Test("an old userMessage line decodes with control nil")
    func oldLineDecodes() throws {
        let line = "{\"isSynthetic\":false,\"text\":\"hi\"}"
        let message = try PersistenceCoding.makeDecoder().decode(UserMessage.self, from: Data(line.utf8))
        #expect(message.text == "hi")
        #expect(message.control == nil)
    }

    @Test("a control origin keeps its caller session through a round trip")
    func callerSessionRoundTrip() throws {
        let caller = SessionID()
        let message = UserMessage(text: "run", control: ControlOrigin(callerSession: caller))
        let data = try PersistenceCoding.makeEncoder().encode(message)
        let decoded = try PersistenceCoding.makeDecoder().decode(UserMessage.self, from: data)
        #expect(decoded == message)
        #expect(decoded.control?.callerSession == caller)
    }
}
