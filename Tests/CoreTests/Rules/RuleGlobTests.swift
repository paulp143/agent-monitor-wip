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
}
