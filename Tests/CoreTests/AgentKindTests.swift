import Testing
@testable import AgentMonitorCore

@Suite("AgentKind")
struct AgentKindTests {
    @Test("rawValues sind stabil, weil sie gespeichert werden (D6)")
    func rawValuesAreStable() {
        #expect(AgentKind.allCases.map(\.rawValue) == ["claude", "agy"])
    }
}
