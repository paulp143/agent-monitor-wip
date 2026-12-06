import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct SkillExpanderTests {
    private func skill(body: String) throws -> Skill {
        try SkillParser.parse(
            folderName: "review",
            skillFile: Data("---\nname: review\n---\n\(body)".utf8)
        ).get()
    }

    @Test("slash name with arguments replaces $ARGUMENTS")
    func argumentsReplacePlaceholder() throws {
        let skills = [try skill(body: "Prüfe $ARGUMENTS gründlich.")]
        let expanded = try #require(SkillExpander.expand("/review src/a.swift", skills: skills))
        #expect(expanded.prompt.hasSuffix("Prüfe src/a.swift gründlich."))
        #expect(expanded.prompt.hasPrefix("Skill \"review\" (from .sylvr/skills/review/SKILL.md):"))
        #expect(expanded.use == SkillUse(name: "review", arguments: "src/a.swift"))
    }

    @Test("an unknown slash command is not expanded")
    func unknownSlashCommandIsNotExpanded() throws {
        let skills = [try skill(body: "Prüfe.")]
        #expect(SkillExpander.expand("/nope x", skills: skills) == nil)
        #expect(SkillExpander.expand("/review:more x", skills: skills) == nil)
        #expect(SkillExpander.expand("kein Befehl", skills: skills) == nil)
    }

    @Test("a bang backtick stays text")
    func bangBacktickStaysText() throws {
        let skills = [try skill(body: "Lies !`git status` aus.")]
        let expanded = try #require(SkillExpander.expand("/review", skills: skills))
        #expect(expanded.prompt.hasSuffix("Lies !`git status` aus."))
        #expect(expanded.use == SkillUse(name: "review", arguments: ""))
    }
}
