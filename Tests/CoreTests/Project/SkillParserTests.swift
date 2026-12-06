import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct SkillParserTests {
    private func skill(_ frontmatter: String, folder: String = "review", body: String = "Prüfe den Code.") -> Result<Skill, SkillRefusal> {
        SkillParser.parse(folderName: folder, skillFile: Data("---\n\(frontmatter)\n---\n\(body)".utf8))
    }

    @Test("allowed-tools refuses the skill")
    func allowedToolsRefusesSkill() {
        #expect(skill("name: review\nallowed-tools: Bash(git:*)") == .failure(.forbiddenKey("allowed-tools")))
        #expect(skill("name: review\nallowedTools: Bash") == .failure(.forbiddenKey("allowedTools")))
    }

    @Test("an unknown key refuses the skill")
    func unknownKeyRefusesSkill() {
        #expect(skill("name: review\nflavour: spicy") == .failure(.unknownKey("flavour")))
        // Keys compare exactly: a differently cased name is an unknown key, not an alias.
        #expect(skill("name: review\nDescription: x") == .failure(.unknownKey("Description")))
    }

    @Test("the name must equal the folder")
    func nameMustEqualFolder() {
        #expect(skill("name: other") == .failure(.nameMismatch))
        #expect(skill("name: Review", folder: "review") == .failure(.invalidName))
        let accepted = skill("name: review\ndescription: Prüft Code\nargument-hint: <datei>")
        #expect(accepted.map(\.name) == .success("review"))
        #expect(accepted.map(\.argumentHint) == .success("<datei>"))
    }

    @Test("a symlinked skill folder outside the project is refused")
    func symlinkedSkillFolderOutsideIsRefused() throws {
        let base = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(base) }
        let projectURL = base.appending(path: "project", directoryHint: .isDirectory)
        let outsideURL = base.appending(path: "outside/review", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)
        try "---\nname: review\n---\nPrüfe.".write(to: outsideURL.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        let project = Project(directory: projectURL)
        try FileManager.default.createDirectory(atPath: project.path + "/.sylvr/skills", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: project.path + "/.sylvr/skills/review",
            withDestinationPath: outsideURL.path(percentEncoded: false)
        )
        #expect(SkillParser.load("review", in: project) == .failure(.file(.outsideProject)))
    }

    @Test("a multi-line frontmatter value refuses the skill")
    func multiLineValueRefusesSkill() {
        #expect(skill("name: review\ndescription: |\n  erste Zeile\n  zweite Zeile") == .failure(.badFrontmatter))
        #expect(skill("name: review\nname: review") == .failure(.badFrontmatter))
        #expect(Result<Skill, SkillRefusal>.failure(.badFrontmatter) == SkillParser.parse(folderName: "review", skillFile: Data("ohne frontmatter".utf8)))
    }
}
