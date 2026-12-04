import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("PersistenceCoding")
struct PersistenceCodingTests {
    private struct Stamped: Codable, Equatable {
        var at: Date
    }

    private func encode(_ date: Date) throws -> String {
        let data = try PersistenceCoding.makeEncoder().encode(Stamped(at: date))
        return try #require(String(data: data, encoding: .utf8))
    }

    @Test("dates are written as ISO 8601 UTC with milliseconds")
    func dateFormat() throws {
        // 2026-12-04T10:15:30.250Z
        let date = Date(timeIntervalSince1970: 1_796_379_330.25)
        #expect(try encode(date) == "{\"at\":\"2026-12-04T10:15:30.250Z\"}")
    }

    @Test("dates without fractional seconds are decoded")
    func decodesWithoutFraction() throws {
        let json = Data("{\"at\":\"2026-12-04T10:15:30Z\"}".utf8)
        let decoded = try PersistenceCoding.makeDecoder().decode(Stamped.self, from: json)
        #expect(decoded.at == Date(timeIntervalSince1970: 1_796_379_330))
    }

    @Test("round trip keeps the date within one millisecond")
    func roundTripTolerance() throws {
        let original = Stamped(at: Date(timeIntervalSince1970: 1_796_379_330.123))
        let data = try PersistenceCoding.makeEncoder().encode(original)
        let decoded = try PersistenceCoding.makeDecoder().decode(Stamped.self, from: data)
        #expect(abs(decoded.at.timeIntervalSince(original.at)) < 0.001)
    }

    @Test("encoder writes one line with sorted keys and unescaped slashes")
    func singleLineSortedOutput() throws {
        struct Pair: Codable { var zeta: String; var alpha: String }
        let data = try PersistenceCoding.makeEncoder().encode(Pair(zeta: "/a/b", alpha: "x"))
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text == "{\"alpha\":\"x\",\"zeta\":\"/a/b\"}")
        #expect(!data.contains(0x0A))
    }

    @Test("a date that is not ISO 8601 throws")
    func invalidDateThrows() {
        let json = Data("{\"at\":\"yesterday\"}".utf8)
        #expect(throws: (any Error).self) {
            try PersistenceCoding.makeDecoder().decode(Stamped.self, from: json)
        }
    }
}
