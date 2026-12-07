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

    @Test func loadDropsRulesThatDoNotFitTheirTool() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let project = Project(directory: root)
        let context = RuleContext(project: project, agentKind: .claude, resolver: RealpathResolver())
        let valid = rule("Bash", "git status", in: project)
        let invalid = rule("Bash", "cat x | sh", in: project)
        try RuleFile.saveRules([valid, invalid], in: root)
        let book = RuleBook(root: root)
        try book.confirmBlocklist(at: Date(timeIntervalSince1970: 1_796_379_000))

        #expect(book.rulesState == .loaded([valid]))
        #expect(book.evaluate(bash("cat x | sh"), context: context) != .allow(invalid))
        #expect(book.evaluate(bash("git status"), context: context) == .allow(valid))
    }

    /// Errors name the file only, never the absolute path (S7 F6).
    @Test func unreadableRulesFileIsNamedByFileNameOnly() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let project = Project(directory: root)
        try Data("not json".utf8).write(to: root.appending(path: RuleFile.rulesFileName))

        #expect(throws: StorageError.unreadableFile(path: RuleFile.rulesFileName)) {
            try RuleFile.saveRules([rule("Bash", "git status", in: project)], in: root)
        }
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

    @Test func theRuleBookGuardsItsOwnStorageRoot() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let project = Project(directory: root)
        let book = RuleBook(root: root)
        try book.confirmBlocklist(at: Date(timeIntervalSince1970: 1_796_379_000))
        try book.add(rule("Bash", "cp x rules.json", in: project))
        let context = RuleContext(project: project, agentKind: .claude, resolver: RealpathResolver())

        #expect(book.evaluate(bash("cp x rules.json"), context: context) == .ask(.ruleStorage))
        #expect(book.evaluate(bash("cp x \(root.path(percentEncoded: false))/blocklist.json"), context: context)
            == .ask(.ruleStorage))
    }

    private func readRequest(_ path: String) -> PermissionRequest {
        PermissionRequest(id: "req-3", toolName: "Read", input: ["file_path": .string(path)])
    }

    /// A scratch folder with the storage at `data/` and a project at `project/`, side by side: a project path does not
    /// name the storage (B2). The book has a confirmed blocklist.
    private func makeBookAndProject() throws -> (base: URL, book: RuleBook, project: Project) {
        let base = try StorageTestSupport.makeScratchFolder()
        let storage = base.appending(path: "data", directoryHint: .isDirectory)
        let folder = base.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let book = RuleBook(root: storage)
        try book.confirmBlocklist(at: Date(timeIntervalSince1970: 1_796_379_000))
        return (base, book, Project(directory: folder))
    }

    @Test func aSlowResolverTimesOutAndAsks() async throws {
        let (base, book, project) = try makeBookAndProject()
        defer { StorageTestSupport.remove(base) }
        try book.add(rule("Read", "src/**", in: project))
        let resolver = BlockingPathResolver(answer: "src/a.swift")
        defer { resolver.release() }
        let context = RuleContext(project: project, agentKind: .claude, resolver: resolver)

        // The resolver blocks until released, so only the timeout can end this call. No wall-clock bound: on a loaded
        // runner the timer may fire late, and the verdict is the contract.
        let verdict = await book.evaluate(readRequest(project.path + "/src/a.swift"), context: context,
                                          within: .milliseconds(50))

        #expect(verdict == .ask(.evaluationTimedOut))
    }

    @Test("a full evaluation queue asks at once and queues nothing more (B3)")
    func aFullQueueAsksAtOnceAndQueuesNothingMore() async throws {
        let (base, book, project) = try makeBookAndProject()
        defer { StorageTestSupport.remove(base) }
        try book.add(rule("Read", "src/**", in: project))
        let resolver = BlockingPathResolver(answer: "src/a.swift")
        defer { resolver.release() }
        let context = RuleContext(project: project, agentKind: .claude, resolver: resolver)

        // The first call blocks the serial queue; each further call is queued and times out.
        for _ in 0..<RuleBook.maxPendingEvaluations {
            let verdict = await book.evaluate(readRequest(project.path + "/src/a.swift"), context: context,
                                              within: .milliseconds(5))
            #expect(verdict == .ask(.evaluationTimedOut))
        }
        #expect(book.pendingEvaluationCount == RuleBook.maxPendingEvaluations)

        // The next request is refused at once: the count does not grow.
        let refused = await book.evaluate(readRequest(project.path + "/src/a.swift"), context: context,
                                          within: .seconds(30))
        #expect(refused == .ask(.evaluationTimedOut))
        #expect(book.pendingEvaluationCount == RuleBook.maxPendingEvaluations)
    }

    @Test func anEvaluationWithinTheLimitReturnsTheVerdict() async throws {
        let (base, book, project) = try makeBookAndProject()
        defer { StorageTestSupport.remove(base) }
        let lsRule = rule("Bash", "ls src", in: project)
        try book.add(lsRule)
        let context = RuleContext(project: project, agentKind: .claude, resolver: RealpathResolver())

        let verdict = await book.evaluate(bash("ls src"), context: context, within: .seconds(2))

        #expect(verdict == .allow(lsRule))
    }

    @Test func aReleasedResolverLetsTheNextEvaluationThrough() async throws {
        let (base, book, project) = try makeBookAndProject()
        defer { StorageTestSupport.remove(base) }
        let readRule = rule("Read", "src/**", in: project)
        try book.add(readRule)
        let resolver = BlockingPathResolver(answer: "src/a.swift")
        let context = RuleContext(project: project, agentKind: .claude, resolver: resolver)

        let first = await book.evaluate(readRequest(project.path + "/src/a.swift"), context: context,
                                        within: .milliseconds(50))
        #expect(first == .ask(.evaluationTimedOut))
        resolver.release()
        let second = await book.evaluate(readRequest(project.path + "/src/a.swift"), context: context,
                                         within: .seconds(2))
        #expect(second == .allow(readRule))
    }
}
