import Testing
@testable import AgentMonitorCore

@Suite("LineDiff")
struct LineDiffTests {
    @Test("nil old text gives all added")
    func nilOldIsAllAdded() {
        #expect(LineDiff.lines(old: nil, new: "one\ntwo") == [.added("one"), .added("two")])
    }

    @Test("a changed line gives removed then added")
    func changedLine() {
        #expect(LineDiff.lines(old: "a\nb", new: "a\nc") == [.same("a"), .removed("b"), .added("c")])
    }

    @Test("equal texts are all same lines")
    func equalTexts() {
        #expect(LineDiff.lines(old: "x\ny", new: "x\ny") == [.same("x"), .same("y")])
    }

    @Test("inputs above 2000 lines fall back to all removed then all added")
    func largeInputFallback() {
        let old = (0..<2001).map { "old \($0)" }.joined(separator: "\n")
        let new = "new"
        let lines = LineDiff.lines(old: old, new: new)
        #expect(lines.count == 2002)
        #expect(lines.first == .removed("old 0"))
        #expect(lines.last == .added("new"))
    }
}
