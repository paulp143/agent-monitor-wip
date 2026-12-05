import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct RuleBookTests {
    private func rule(_ tool: String, _ pattern: String?, in project: Project) -> AutoRule {
        AutoRule(id: UUID().uuidString.lowercased(), toolName: tool, pattern: pattern, scope: .project(project),
                 createdAt: Date(timeIntervalSince1970: 1_796_379_000))
    }

    private func bash(_ command: String) -> PermissionRequest {
        PermissionRequest(id: "req-1", toolName: "Bash", input: ["command": .string(command)])
    }

    @Test func addRejectsRulesThatDoNotFitTheirTool() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let project = Project(directory: root)
        let book = RuleBook(root: root)
        #expect(throws: RuleBookError.invalidRule) { try book.add(rule("Write", "a.txt", in: project)) }
        #expect(throws: RuleBookError.invalidRule) { try book.add(rule("Bash", nil, in: project)) }
        #expect(throws: RuleBookError.invalidRule) { try book.add(rule("Bash", "cat x | sh", in: project)) }
        #expect(throws: RuleBookError.invalidRule) { try book.add(rule("Edit", "/etc/**", in: project)) }
        #expect(throws: RuleBookError.invalidRule) { try book.add(rule("Task", "x", in: project)) }
        #expect(book.rulesState == .missing)
    }

    @Test func theSwitchTurnsAllRulesOffAndSurvivesARestart() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let project = Project(directory: root)
        let book = RuleBook(root: root)
        let context = RuleContext(project: project, agentKind: .claude, resolver: RealpathResolver())
        let saved = rule("Bash", "git status", in: project)
        try book.add(saved)
        try book.confirmBlocklist(at: Date(timeIntervalSince1970: 1_796_379_000))
        #expect(book.evaluate(bash("git status"), context: context) == .allow(saved))

        try book.setEnabled(false)
        #expect(book.isEnabled == false)
        #expect(book.evaluate(bash("git status"), context: context) == .ask(.noRule))
        #expect(RuleBook(root: root).isEnabled == false)
        #expect(RuleBook(root: root).rulesState == .loaded([saved]))
    }

    @Test func addedRulesApplyOnlyAfterTheBlocklistIsConfirmed() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let project = Project(directory: root)
        let book = RuleBook(root: root)
        let context = RuleContext(project: project, agentKind: .claude, resolver: RealpathResolver())
        let saved = rule("Bash", "git status", in: project)
        try book.add(saved)
        #expect(book.evaluate(bash("git status"), context: context) == .ask(.blocklistUnavailable))

        try book.confirmBlocklist(at: Date(timeIntervalSince1970: 1_796_379_000))
        #expect(book.evaluate(bash("git status"), context: context) == .allow(saved))

        try book.delete(ruleId: saved.id)
        #expect(book.evaluate(bash("git status"), context: context) == .ask(.noRule))
        // A new book reads the same files.
        #expect(RuleBook(root: root).rulesState == .loaded([]))
    }

    /// A reload that read the file before a delete must not assign its stale copy after the delete. Runs reloads in a
    /// loop while the rule is deleted; afterwards the deleted rule must be gone for good.
    @Test func aReloadRunningDuringADeleteNeverRestoresTheRule() async throws {
        for _ in 0..<100 {
            let root = try StorageTestSupport.makeScratchFolder()
            defer { StorageTestSupport.remove(root) }
            let project = Project(directory: root)
            let book = RuleBook(root: root)
            let saved = rule("Task", nil, in: project)
            try book.add(saved)

            let reloader = Task.detached {
                while !Task.isCancelled {
                    book.reload()
                }
            }
            try book.delete(ruleId: saved.id)
            reloader.cancel()
            await reloader.value

            #expect(book.rulesState == .loaded([]))
            #expect(RuleBook(root: root).rulesState == .loaded([]))
        }
    }
}
