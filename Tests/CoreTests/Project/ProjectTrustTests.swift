import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct ProjectTrustTests {
    private let project = Project(directory: URL(filePath: "/private/var/amw-trust-test", directoryHint: .isDirectory))

    @Test("a changed digest is untrusted")
    func changedDigestIsUntrusted() {
        let approvedText = SystemPromptComposer.compose(
            ProjectConfig(instructions: "Antworte knapp.", contextFiles: [], issues: [])
        )
        let changedText = SystemPromptComposer.compose(
            ProjectConfig(instructions: "Antworte ausführlich.", contextFiles: [], issues: [])
        )
        let approved = ProjectTrust.digest(composed: approvedText, skills: [])
        let changed = ProjectTrust.digest(composed: changedText, skills: [])
        var trust = ProjectTrust()
        trust.approve(approved, for: project)
        #expect(trust.isTrusted(approved, for: project))
        #expect(!trust.isTrusted(changed, for: project))
        // Trust is per project.
        let other = Project(directory: URL(filePath: "/private/var/amw-trust-other", directoryHint: .isDirectory))
        #expect(!trust.isTrusted(approved, for: other))
    }

    @Test("a changed skill body is untrusted")
    func changedSkillBodyIsUntrusted() {
        let skill = ProjectTrustSkill(name: "review", skillFile: Data("---\nname: review\n---\nPrüfe.".utf8))
        let changed = ProjectTrustSkill(name: "review", skillFile: Data("---\nname: review\n---\nPrüfe alles.".utf8))
        let approved = ProjectTrust.digest(composed: nil, skills: [skill])
        let after = ProjectTrust.digest(composed: nil, skills: [changed])
        #expect(approved != after)
        var trust = ProjectTrust()
        trust.approve(approved, for: project)
        #expect(!trust.isTrusted(after, for: project))
    }

    @Test("the digest does not depend on the order of the skills")
    func skillOrderDoesNotMatter() {
        let alpha = ProjectTrustSkill(name: "alpha", skillFile: Data("a".utf8))
        let beta = ProjectTrustSkill(name: "beta", skillFile: Data("b".utf8))
        #expect(ProjectTrust.digest(composed: "x", skills: [alpha, beta]) == ProjectTrust.digest(composed: "x", skills: [beta, alpha]))
    }
}
