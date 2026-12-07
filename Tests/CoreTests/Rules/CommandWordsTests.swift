import Testing
@testable import AgentMonitorCore

@Suite struct CommandWordsTests {
    @Test("split removes quotes and splits on spaces and tabs")
    func splitRemovesQuotesAndSplitsOnSpacesAndTabs() {
        #expect(CommandWords.split("cat 'a b'\t\"c\"") == ["cat", "a", "b", "c"])
    }

    @Test("path parts split at equals, colon and comma")
    func pathPartsSplitAtEqualsColonAndComma() {
        #expect(CommandWords.pathParts("--file=../x").map(String.init) == ["--file", "../x"])
        #expect(CommandWords.pathParts("a:b,c").map(String.init) == ["a", "b", "c"])
    }

    @Test("absolute, home and parent words are path escapes",
          arguments: ["/etc/hosts", "~/.ssh/id_rsa", "../x", "a/../b", "--file=/etc/x", "HEAD:../x",
                      "x,/y", "'/etc/hosts'", "main..dev", "https://example.com",
                      "-f/etc/passwd", "-I/etc", "-C/", "+@/x", "--/etc"])
    func pathEscapes(word: String) {
        #expect(CommandWords.isPathEscape(word))
    }

    @Test("ordinary words are no path escape", arguments: ["src/a.swift", "./build", "-la", "a.b", "file.", "-f", "-Ibuild"])
    func ordinaryWordsAreNoPathEscape(word: String) {
        #expect(!CommandWords.isPathEscape(word))
    }

    @Test("the escape mask marks only the characters of escape words")
    func escapeMaskMarksOnlyCharactersOfEscapeWords() {
        let mask = CommandWords.escapeMask(Array("cat /etc/x src"))
        #expect(mask.count == 14)
        #expect(mask[0..<4].allSatisfy { !$0 })
        #expect(mask[4..<10].allSatisfy { $0 })
        #expect(mask[10..<14].allSatisfy { !$0 })
    }
}
