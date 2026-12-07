import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct RuleEngineTests {
    /// A canonical project folder in a scratch folder. The scratch folder is removed by the caller.
    private func makeProject() throws -> (base: URL, project: Project) {
        let base = try StorageTestSupport.makeScratchFolder()
        let folder = base.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (base, Project(directory: folder))
    }

    private func context(_ project: Project, agent: AgentKind = .claude) -> RuleContext {
        RuleContext(project: project, agentKind: agent, resolver: RealpathResolver())
    }

    private func rule(_ id: String, _ tool: String, _ pattern: String?, scope: RuleScope, day: Double = 1) -> AutoRule {
        AutoRule(id: id, toolName: tool, pattern: pattern, scope: scope, createdAt: Date(timeIntervalSince1970: day))
    }

    private func bash(_ command: String) -> PermissionRequest {
        PermissionRequest(id: "req-1", toolName: "Bash", input: .object(["command": .string(command)]))
    }

    private func file(_ tool: String, _ path: String) -> PermissionRequest {
        PermissionRequest(id: "req-2", toolName: tool, input: .object(["file_path": .string(path)]))
    }

    private func isAsk(_ verdict: RuleVerdict) -> Bool {
        if case .ask = verdict { return true }
        return false
    }

    @Test func aMatchingRuleAllows() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [rule("r1", "Bash", "git status", scope: .project(project))]
        let verdict = RuleEngine.evaluate(bash("git status"), context: context(project), rules: rules, blocklist: .draft)
        #expect(verdict == .allow(rules[0]))
        let readRules = [rule("r2", "Read", "src/**", scope: .project(project))]
        let read = file("Read", project.path + "/src/deep/a.swift")
        #expect(RuleEngine.evaluate(read, context: context(project), rules: readRules, blocklist: .draft) == .allow(readRules[0]))
    }

    @Test func theBlocklistWinsOverAMatchingProjectRule() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [rule("r1", "Bash", "rm x", scope: .project(project))]
        #expect(isAsk(RuleEngine.evaluate(bash("rm x"), context: context(project), rules: rules, blocklist: .draft)))
    }

    @Test func aCompoundCommandNeverMatches() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [rule("r1", "Bash", "echo *", scope: .project(project))]
        #expect(isAsk(RuleEngine.evaluate(bash("echo a; echo b"), context: context(project), rules: rules, blocklist: .draft)))
        #expect(isAsk(RuleEngine.evaluate(bash("echo $HOME"), context: context(project), rules: rules, blocklist: .draft)))
    }

    @Test func aPathOutsideTheProjectNeverMatches() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [rule("r1", "Edit", "**", scope: .project(project))]
        #expect(isAsk(RuleEngine.evaluate(file("Edit", "/etc/hosts"), context: context(project), rules: rules, blocklist: .draft)))
        #expect(isAsk(RuleEngine.evaluate(file("Edit", "relative/x.swift"), context: context(project), rules: rules, blocklist: .draft)))
    }

    @Test func aProjectRuleWinsOverAnAgentTypeRule() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [
            rule("agent", "Bash", "git status", scope: .agentKind(.claude), day: 1),
            rule("project", "Bash", "git status", scope: .project(project), day: 2),
        ]
        let verdict = RuleEngine.evaluate(bash("git status"), context: context(project), rules: rules, blocklist: .draft)
        #expect(verdict == .allow(rules[1]))
        let otherProject = rule("other", "Bash", "git status", scope: .project(Project(directory: base)), day: 0)
        let elsewhere = RuleEngine.evaluate(bash("git status"), context: context(project), rules: [otherProject], blocklist: .draft)
        #expect(isAsk(elsewhere))
    }

    @Test func askUserQuestionNeverMatches() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [rule("r1", "AskUserQuestion", nil, scope: .project(project))]
        let question = PermissionRequest(id: "req-3", toolName: "AskUserQuestion", input: .object([:]))
        #expect(isAsk(RuleEngine.evaluate(question, context: context(project), rules: rules, blocklist: .draft)))
    }

    @Test func noConfirmedBlocklistAsks() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [rule("r1", "Bash", "git status", scope: .project(project))]
        #expect(isAsk(RuleEngine.evaluate(bash("git status"), context: context(project), rules: rules, blocklist: nil)))
    }

    @Test func dotGitHooksMatchesDotGitGlobCaseInsensitively() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [rule("r1", "Edit", "**", scope: .project(project))]
        let verdict = RuleEngine.evaluate(file("Edit", project.path + "/.Git/hooks/pre-commit"),
                                          context: context(project), rules: rules, blocklist: .draft)
        #expect(isAsk(verdict))
    }

    // MARK: - Storage guard and sensitive names (B1, B2)

    @Test func aCommandNamingTheStorageRootAsksEvenWithAnExactRule() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let storage = base.appending(path: "data", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let guardian = RuleStorageGuard(storageRoot: storage, home: base.path(percentEncoded: false))
        let rules = [rule("r1", "Bash", "cp a.txt rules.json", scope: .project(project))]
        let verdict = RuleEngine.evaluate(bash("cp a.txt rules.json"), context: context(project), rules: rules,
                                          blocklist: .draft, storageGuard: guardian)
        #expect(verdict == .ask(.ruleStorage))
    }

    @Test func anEditOfARuleFileInsideTheProjectAsks() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let storage = URL(filePath: project.path + "/data", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let guardian = RuleStorageGuard(storageRoot: storage, home: base.path(percentEncoded: false))
        let rules = [rule("r1", "Edit", "**", scope: .project(project))]
        let verdict = RuleEngine.evaluate(file("Edit", project.path + "/data/rules.json"), context: context(project),
                                          rules: rules, blocklist: .draft, storageGuard: guardian)
        #expect(verdict == .ask(.ruleStorage))
    }

    @Test func aWriteToTheStorageAsksBeforeAnyRuleShape() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let storage = URL(filePath: project.path + "/data", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let guardian = RuleStorageGuard(storageRoot: storage, home: base.path(percentEncoded: false))
        let rules = [rule("r1", "Write", "**", scope: .project(project))]
        let verdict = RuleEngine.evaluate(file("Write", project.path + "/data/rules.json"), context: context(project),
                                          rules: rules, blocklist: .draft, storageGuard: guardian)
        #expect(verdict == .ask(.ruleStorage))
    }

    @Test func aSymlinkInsideTheProjectResolvingIntoTheStorageAsks() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let storage = URL(filePath: project.path + "/data", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let rulesFile = storage.appending(path: "rules.json")
        try Data("{}".utf8).write(to: rulesFile)
        // The link has a harmless name; its resolved path is inside the project and inside the storage.
        let link = URL(filePath: project.path + "/notes.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: rulesFile)
        let guardian = RuleStorageGuard(storageRoot: storage, home: base.path(percentEncoded: false))
        let rules = [rule("r1", "Read", "**", scope: .project(project))]
        let verdict = RuleEngine.evaluate(file("Read", link.path(percentEncoded: false)), context: context(project),
                                          rules: rules, blocklist: .draft, storageGuard: guardian)
        #expect(verdict == .ask(.ruleStorage))
    }

    @Test func aWildcardDoesNotConsumeAPathGluedToAnOption() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [rule("r1", "Bash", "grep *", scope: .project(project))]
        let verdict = RuleEngine.evaluate(bash("grep -f/etc/passwd x"), context: context(project), rules: rules,
                                          blocklist: .draft)
        #expect(isAsk(verdict))
    }

    @Test func aSensitiveBashWordAsksInsideTheProject() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [rule("r1", "Bash", "cat *", scope: .project(project))]
        let verdict = RuleEngine.evaluate(bash("cat .env"), context: context(project), rules: rules, blocklist: .draft)
        #expect(verdict == .ask(.blocklisted(BlocklistEntry(toolName: "Read", pattern: "**/.env*"))))
    }

    @Test func aWildcardRuleDoesNotAllowReadingOutsideTheProject() throws {
        let (base, project) = try makeProject()
        defer { StorageTestSupport.remove(base) }
        let rules = [rule("r1", "Bash", "cat *", scope: .project(project))]
        #expect(RuleEngine.evaluate(bash("cat /etc/hosts"), context: context(project), rules: rules, blocklist: .draft)
            == .ask(.noRule))
        #expect(RuleEngine.evaluate(bash("cat ../x"), context: context(project), rules: rules, blocklist: .draft)
            == .ask(.noRule))
    }
}
