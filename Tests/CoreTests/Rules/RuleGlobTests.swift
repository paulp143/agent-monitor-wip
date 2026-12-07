import Testing
@testable import AgentMonitorCore

@Suite struct RuleGlobTests {
    @Test func starDoesNotCrossASlashInPathMode() throws {
        let glob = try #require(RuleGlob(pattern: "src/*.swift", mode: .path))
        #expect(glob.matches("src/main.swift"))
        #expect(!glob.matches("src/nested/main.swift"))
    }

    @Test func doubleStarMatchesZeroOrMoreComponents() throws {
        let glob = try #require(RuleGlob(pattern: "src/**/main.swift", mode: .path))
        #expect(glob.matches("src/main.swift"))
        #expect(glob.matches("src/a/b/main.swift"))
        #expect(!glob.matches("lib/main.swift"))
        let env = try #require(RuleGlob(pattern: "**/.env*", mode: .path))
        #expect(env.matches(".env"))
        #expect(env.matches("config/prod/.env.local"))
    }

    @Test func pathModeIsCaseInsensitive() throws {
        let glob = try #require(RuleGlob(pattern: ".git/**", mode: .path))
        #expect(glob.matches(".Git/hooks/pre-commit"))
    }

    @Test func questionMarkAndBracketsAreLiteral() throws {
        let question = try #require(RuleGlob(pattern: "a?b", mode: .path))
        #expect(question.matches("a?b"))
        #expect(!question.matches("axb"))
        let brackets = try #require(RuleGlob(pattern: "log[1].txt", mode: .path))
        #expect(brackets.matches("log[1].txt"))
        #expect(!brackets.matches("log1.txt"))
    }

    @Test func starDoesNotMatchAQuoteOrEqualsSign() throws {
        let glob = try #require(RuleGlob(pattern: "git *", mode: .command))
        #expect(glob.matches("git status"))
        #expect(glob.matches("git log --oneline"))
        #expect(!glob.matches("git -c core.fsmonitor='rm -rf ~' status"))
        #expect(!glob.matches("git commit -m \"x\""))
        #expect(!glob.matches("git diff a=b"))
    }

    @Test func commandModeIsCaseSensitive() throws {
        let glob = try #require(RuleGlob(pattern: "git status", mode: .command))
        #expect(!glob.matches("Git status"))
    }

    @Test func invalidPatternsAreRejected() {
        #expect(RuleGlob(pattern: "", mode: .path) == nil)
        #expect(RuleGlob(pattern: "/etc/hosts", mode: .path) == nil)
        #expect(RuleGlob(pattern: "src/../secrets", mode: .path) == nil)
        #expect(RuleGlob(pattern: "git* status", mode: .command) == nil)
        #expect(RuleGlob(pattern: "   ", mode: .command) == nil)
    }

    // MARK: - Path escapes in command mode (B1a)

    private func command(_ pattern: String) throws -> RuleGlob {
        try #require(RuleGlob(pattern: pattern, mode: .command))
    }

    @Test("a wildcard never matches an absolute or home path word")
    func aWildcardNeverMatchesAnAbsolutePathWord() throws {
        let glob = try command("cat *")
        #expect(!glob.matches("cat /etc/hosts"))
        #expect(!glob.matches("cat ~/x"))
        #expect(glob.matches("cat src/a.txt"))
    }

    @Test("a wildcard never matches a parent escape word")
    func aWildcardNeverMatchesAParentEscapeWord() throws {
        #expect(!(try command("cat *")).matches("cat ../secret"))
        #expect(!(try command("cat *")).matches("cat a/../../b"))
        #expect(!(try command("git log *")).matches("git log main..HEAD"))
    }

    @Test("a wildcard after a literal prefix cannot reach an absolute word")
    func aWildcardAfterALiteralPrefixCannotReachAnAbsoluteWord() throws {
        #expect(!(try command("cat /etc/*")).matches("cat /etc/hosts"))
    }

    @Test("an exact pattern still matches an absolute path, literal characters are not checked")
    func anExactPatternStillMatchesAnAbsolutePath() throws {
        #expect((try command("cat /etc/hosts")).matches("cat /etc/hosts"))
        #expect((try command("cat /etc/hosts*")).matches("cat /etc/hosts"))
    }

    @Test("a wildcard still matches the other words of a command")
    func aWildcardStillMatchesOtherWords() throws {
        let glob = try command("cp * /tmp/out")
        #expect(glob.matches("cp a.txt /tmp/out"))
        #expect(!glob.matches("cp /etc/x /tmp/out"))
    }
}
