import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ProcessExit, ProcessTermination and StopStage: persisted form")
struct ProcessExitCodingTests {
    private func json<T: Encodable>(_ value: T) throws -> String {
        let data = try PersistenceCoding.makeEncoder().encode(value)
        return try #require(String(data: data, encoding: .utf8))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        try PersistenceCoding.makeDecoder().decode(type, from: Data(text.utf8))
    }

    @Test("terminations use a kind discriminator")
    func terminationGolden() throws {
        #expect(try json(ProcessTermination.exited(code: 0)) == "{\"code\":0,\"kind\":\"exited\"}")
        #expect(try json(ProcessTermination.signaled(signal: 9)) == "{\"kind\":\"signaled\",\"signal\":9}")
        #expect(try json(ProcessTermination.unknown(errno: 10)) == "{\"errno\":10,\"kind\":\"unknown\"}")
    }

    @Test("an unknown termination kind throws")
    func unknownTerminationKindThrows() {
        #expect(throws: (any Error).self) {
            try decode(ProcessTermination.self, "{\"kind\":\"vanished\"}")
        }
    }

    @Test("stop stages are stored by name, not by their Int raw value")
    func stopStageNames() throws {
        #expect(try json(StopStage.kill) == "\"kill\"")
        #expect(try json(StopStage.closeStdin) == "\"closeStdin\"")
        #expect(try decode(StopStage.self, "\"terminate\"") == .terminate)
        #expect(throws: (any Error).self) { try decode(StopStage.self, "3") }
    }

    @Test("an exit without a stop request omits stopStage")
    func exitWithoutStopStage() throws {
        let exit = ProcessExit(termination: .exited(code: 0), stopRequested: false, stopStage: nil)
        #expect(try json(exit) == "{\"stopRequested\":false,\"termination\":{\"code\":0,\"kind\":\"exited\"}}")
    }

    @Test("an exit after a stop request keeps the stage that ended it")
    func exitWithStopStage() throws {
        let exit = ProcessExit(termination: .signaled(signal: 9), stopRequested: true, stopStage: .kill)
        #expect(try json(exit) == "{\"stopRequested\":true,\"stopStage\":\"kill\",\"termination\":{\"kind\":\"signaled\",\"signal\":9}}")
    }

    @Test("ProcessExit round trips")
    func exitRoundTrip() throws {
        let exit = ProcessExit(termination: .unknown(errno: 10), stopRequested: true, stopStage: .terminate)
        let decoded = try decode(ProcessExit.self, try json(exit))
        #expect(decoded == exit)
    }
}
