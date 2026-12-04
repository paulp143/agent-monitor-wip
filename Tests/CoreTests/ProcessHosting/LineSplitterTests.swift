import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("LineSplitter")
struct LineSplitterTests {
    private func texts(_ lines: [ProcessLine]) -> [String] { lines.map(\.text) }

    @Test("Splits on \\n only and strips a preceding \\r")
    func splitsOnNewlineOnly() {
        var splitter = LineSplitter(maxLineBytes: 100)
        let lines = splitter.append(Array("a\nb\r\nc\u{2028}d\n".utf8))
        #expect(texts(lines) == ["a", "b", "c\u{2028}d"])
        #expect(splitter.finish() == nil)
    }

    @Test("Joins lines spread over several chunks")
    func joinsPartialChunks() {
        var splitter = LineSplitter(maxLineBytes: 100)
        #expect(splitter.append(Array("hel".utf8)).isEmpty)
        #expect(texts(splitter.append(Array("lo\nwor".utf8))) == ["hello"])
        #expect(splitter.finish()?.text == "wor")
    }

    @Test("Keeps empty lines")
    func keepsEmptyLines() {
        var splitter = LineSplitter(maxLineBytes: 100)
        #expect(texts(splitter.append(Array("\n\nx\n".utf8))) == ["", "", "x"])
    }

    @Test("Truncates an overlong line and drops the rest up to \\n")
    func truncatesLongLines() {
        var splitter = LineSplitter(maxLineBytes: 4)
        var lines = splitter.append(Array("abcdefg".utf8))
        lines += splitter.append(Array("hij\nok\n".utf8))
        #expect(lines.count == 2)
        #expect(lines[0] == ProcessLine(bytes: Data("abcd".utf8), isTruncated: true))
        #expect(lines[1] == ProcessLine(bytes: Data("ok".utf8), isTruncated: false))
    }

    @Test("A line of exactly maxLineBytes is not truncated")
    func exactLimitIsNotTruncated() {
        var splitter = LineSplitter(maxLineBytes: 3)
        #expect(splitter.append(Array("abc\n".utf8)) == [ProcessLine(bytes: Data("abc".utf8))])
    }

    @Test("Keeps invalid UTF-8 in bytes, text replaces it")
    func keepsInvalidUTF8() {
        var splitter = LineSplitter(maxLineBytes: 100)
        let lines = splitter.append([0xFF, 0x61, 0x0A])
        #expect(lines.first?.bytes == Data([0xFF, 0x61]))
        #expect(lines.first?.text == "\u{FFFD}a")
    }
}
