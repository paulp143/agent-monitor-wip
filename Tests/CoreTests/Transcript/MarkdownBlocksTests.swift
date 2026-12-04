import Testing
@testable import AgentMonitorCore

@Suite("MarkdownBlocks")
struct MarkdownBlocksTests {
    @Test("a fenced block keeps its language")
    func fencedLanguage() {
        #expect(MarkdownBlock.parse("```swift\nlet x = 1\n```") == [.code(language: "swift", text: "let x = 1")])
    }

    @Test("a fence without language has nil language")
    func fencedWithoutLanguage() {
        #expect(MarkdownBlock.parse("```\nplain\n```") == [.code(language: nil, text: "plain")])
    }

    @Test("headings, lists, quotes, rules and paragraphs")
    func mixedBlocks() {
        let text = """
        # Title

        First line
        second line

        - item
        1. step

        > quoted
        ---
        """
        #expect(MarkdownBlock.parse(text) == [
            .heading(level: 1, text: "Title"),
            .paragraph("First line\nsecond line"),
            .listItem(ordered: false, text: "item"),
            .listItem(ordered: true, text: "step"),
            .quote("quoted"),
            .rule,
        ])
    }

    @Test("an unterminated fence runs to the end of the text")
    func unterminatedFence() {
        #expect(MarkdownBlock.parse("```\nabc") == [.code(language: nil, text: "abc")])
    }
}
