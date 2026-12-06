import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct RuleFileTests {
    private func rule(_ id: String, in root: URL) -> AutoRule {
        AutoRule(id: id, toolName: "Bash", pattern: "git status",
                 scope: .project(Project(directory: root)),
                 createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func write(_ text: String, to name: String, in root: URL) throws {
        try Data(text.utf8).write(to: root.appending(path: name))
    }

    @Test func rulesFileIsCreated0600AndWrittenAtomically() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try RuleFile.saveRules([rule("a", in: root)], in: root)
        try RuleFile.saveRules([rule("a", in: root), rule("b", in: root)], in: root)
        let path = root.appending(path: RuleFile.rulesFileName).path(percentEncoded: false)
        #expect(try StorageTestSupport.permissions(of: path) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)) == [RuleFile.rulesFileName])
        #expect(RuleFile.loadRules(in: root) == .loaded([rule("a", in: root), rule("b", in: root)]))
    }

    @Test func aCorruptRulesFileDisablesRulesAndIsNotOverwritten() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try write("{ not json", to: RuleFile.rulesFileName, in: root)
        #expect(RuleFile.loadRules(in: root) == .unreadable)
        #expect(throws: StorageError.self) { try RuleFile.saveRules([rule("a", in: root)], in: root) }
        let kept = try String(contentsOf: root.appending(path: RuleFile.rulesFileName), encoding: .utf8)
        #expect(kept == "{ not json")
    }

    @Test func aMissingRulesFileHasNoRules() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        #expect(RuleFile.loadRules(in: root) == .missing)
    }

    @Test func aMissingBlocklistIsUnconfirmed() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        #expect(RuleFile.loadBlocklist(in: root) == .unconfirmed)
    }

    @Test func aConfirmedBlocklistAppliesTheDraft() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try RuleFile.confirmBlocklist(in: root, at: Date(timeIntervalSince1970: 1_700_000_000))
        guard case .confirmed(let blocklist) = RuleFile.loadBlocklist(in: root) else {
            Issue.record("the confirmed blocklist does not load as confirmed")
            return
        }
        #expect(blocklist.entries == Blocklist.draft.entries)
    }

    @Test func anEmptiedBlocklistFileStillAppliesTheDraft() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try write("""
        {"formatVersion":1,"draftVersion":\(Blocklist.currentDraftVersion),"confirmedAt":"2026-12-05T10:00:00.000Z","added":[]}
        """, to: RuleFile.blocklistFileName, in: root)
        guard case .confirmed(let blocklist) = RuleFile.loadBlocklist(in: root) else {
            Issue.record("an emptied blocklist file is not confirmed")
            return
        }
        #expect(blocklist.entries == Blocklist.draft.entries)
    }

    @Test func aDraftVersionMismatchIsUnconfirmed() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try write("""
        {"formatVersion":1,"draftVersion":\(Blocklist.currentDraftVersion + 1),"confirmedAt":"2026-12-05T10:00:00.000Z","added":[]}
        """, to: RuleFile.blocklistFileName, in: root)
        #expect(RuleFile.loadBlocklist(in: root) == .unconfirmed)
    }

    @Test func aCorruptOrSymlinkedBlocklistIsUnreadable() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try write("", to: RuleFile.blocklistFileName, in: root)
        #expect(RuleFile.loadBlocklist(in: root) == .unreadable)
        try FileManager.default.removeItem(at: root.appending(path: RuleFile.blocklistFileName))
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: RuleFile.blocklistFileName).path(percentEncoded: false),
            withDestinationPath: root.appending(path: "elsewhere.json").path(percentEncoded: false))
        #expect(RuleFile.loadBlocklist(in: root) == .unreadable)
    }
}
