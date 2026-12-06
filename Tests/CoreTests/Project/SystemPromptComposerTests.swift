import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct SystemPromptComposerTests {
    @Test("output is deterministic and tags each file")
    func deterministicAndTagged() throws {
        let config = ProjectConfig(
            instructions: "Antworte knapp.",
            contextFiles: [
                ContextFile(path: "docs/arch.md", status: .included(text: "Architektur")),
                ContextFile(path: "notes.md", status: .skipped(.overBudget)),
                ContextFile(path: "todo.md", status: .included(text: "Offen")),
            ],
            issues: []
        )
        let first = try #require(SystemPromptComposer.compose(config))
        #expect(first == SystemPromptComposer.compose(config))
        #expect(first.hasPrefix("Antworte knapp."))
        #expect(first.contains(#"<sylvr-context path="docs/arch.md">"#))
        #expect(first.contains("Architektur\n</sylvr-context>"))
        #expect(first.contains(#"<sylvr-context path="todo.md">"#))
        // A skipped file is not composed at all.
        #expect(!first.contains("notes.md"))
        // The files keep their list order.
        let archRange = try #require(first.range(of: "docs/arch.md"))
        let todoRange = try #require(first.range(of: "todo.md"))
        #expect(archRange.lowerBound < todoRange.lowerBound)
    }

    @Test("nothing configured gives nil")
    func nothingConfiguredIsNil() {
        #expect(SystemPromptComposer.compose(ProjectConfig(instructions: nil, contextFiles: [], issues: [])) == nil)
        let onlySkipped = ProjectConfig(
            instructions: nil,
            contextFiles: [ContextFile(path: "a.md", status: .skipped(.overBudget))],
            issues: []
        )
        #expect(SystemPromptComposer.compose(onlySkipped) == nil)
    }
}
