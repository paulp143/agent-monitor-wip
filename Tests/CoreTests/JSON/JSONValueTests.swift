import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("JSONValue")
struct JSONValueTests {
    private func parse(_ text: String) throws -> JSONValue {
        try JSONValue(parsing: Data(text.utf8))
    }

    @Test("parses every JSON type")
    func parsesEveryType() throws {
        #expect(try parse("null") == .null)
        #expect(try parse("true") == .bool(true))
        #expect(try parse("\"s\"") == .string("s"))
        #expect(try parse("[1, \"a\"]") == .array([.integer(1), .string("a")]))
        #expect(try parse("{\"k\": false}") == .object(["k": .bool(false)]))
    }

    @Test("integers stay integers and doubles stay doubles")
    func numbersKeepTheirKind() throws {
        #expect(try parse("3") == .integer(3))
        #expect(try parse("1.5") == .double(1.5))
        #expect(try parse("-7") == .integer(-7))
    }

    @Test("a number is an integer when Int64 accepts it, so 1.0 is an integer and Int64.max plus one is a double")
    func integralNumbersAreIntegers() throws {
        #expect(try parse("1.0") == .integer(1))
        #expect(try parse("18446744073709551615") == .double(Double(UInt64.max)))
    }

    @Test("a boolean is never an integer")
    func booleanIsNotInteger() throws {
        #expect(try parse("true").int64Value == nil)
        #expect(try parse("true").boolValue == true)
    }

    @Test("top-level fragments are allowed")
    func fragmentsAreAllowed() throws {
        #expect(try parse("\"text\"").stringValue == "text")
        #expect(try parse("42").int64Value == 42)
    }

    @Test("non-JSON input throws")
    func invalidInputThrows() {
        #expect(throws: (any Error).self) { try parse("{not json") }
        #expect(throws: (any Error).self) { try parse("") }
    }

    @Test("encode and decode round trip keeps integer and double apart")
    func codableRoundTrip() throws {
        let value: JSONValue = .object([
            "count": .integer(0),
            "cost": .double(0.25),
            "tags": .array([.string("a"), .null, .bool(true)]),
        ])
        let data = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(JSONValue.self, from: data) == value)
    }

    @Test("serialized is single-line, sorted keys, slashes unescaped")
    func serializedFormat() throws {
        let value: JSONValue = .object(["b": .string("/x/y"), "a": .integer(1)])
        let text = try #require(String(data: try value.serialized(), encoding: .utf8))
        #expect(text == "{\"a\":1,\"b\":\"/x/y\"}")
    }

    @Test("line separators inside strings are escaped, so no 0x0A byte appears")
    func newlinesAreEscaped() throws {
        let value: JSONValue = .string("first\nsecond\u{2028}third")
        let data = try value.serialized()
        #expect(!data.contains(0x0A))
        #expect(try JSONValue(parsing: data) == value)
    }

    @Test("subscripts return nil for the wrong type or a missing key")
    func subscriptsAreTypeSafe() throws {
        let object = try parse("{\"a\": [10, 20]}")
        #expect(object["a"]?[1] == .integer(20))
        #expect(object["missing"] == nil)
        #expect(object[0] == nil)
        #expect(object["a"]?[5] == nil)
        #expect(JSONValue.string("x")["a"] == nil)
        #expect(JSONValue.string("x")[0] == nil)
    }

    @Test("int64Value accepts integral doubles only")
    func int64Conversion() {
        #expect(JSONValue.double(2.0).int64Value == 2)
        #expect(JSONValue.double(2.5).int64Value == nil)
        #expect(JSONValue.integer(Int64.max).int64Value == Int64.max)
    }

    @Test("doubleValue accepts integers and doubles")
    func doubleConversion() {
        #expect(JSONValue.integer(3).doubleValue == 3.0)
        #expect(JSONValue.double(1.5).doubleValue == 1.5)
        #expect(JSONValue.string("1").doubleValue == nil)
    }

    @Test("typed accessors return nil for other cases")
    func accessorsRejectOtherCases() {
        #expect(JSONValue.integer(1).stringValue == nil)
        #expect(JSONValue.string("a").arrayValue == nil)
        #expect(JSONValue.array([]).objectValue == nil)
        #expect(JSONValue.null.isNull)
        #expect(!JSONValue.integer(0).isNull)
    }

    @Test("literals build the matching cases")
    func literals() {
        let value: JSONValue = ["n": nil, "b": true, "i": 4, "d": 2.5, "s": "t", "a": [1, 2]]
        #expect(value["n"] == .null)
        #expect(value["b"] == .bool(true))
        #expect(value["i"] == .integer(4))
        #expect(value["d"] == .double(2.5))
        #expect(value["s"] == .string("t"))
        #expect(value["a"] == .array([.integer(1), .integer(2)]))
    }
}
