import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct BlocklistStatusTests {
    private let allRules: [RuleFile.RulesState] = [.missing, .loaded([]), .unreadable]

    @Test("a first start, with no file at all, is not confirmed and not an error")
    func aFirstStartIsNotConfirmed() {
        #expect(BlocklistStatus(blocklist: .missing, rules: .missing) == .notConfirmed)
    }

    @Test("a missing blocklist while rules exist is missing or damaged")
    func aMissingFileWhileRulesExistIsMissingOrDamaged() {
        #expect(BlocklistStatus(blocklist: .missing, rules: .loaded([])) == .missingOrDamaged)
        #expect(BlocklistStatus(blocklist: .missing, rules: .unreadable) == .missingOrDamaged)
    }

    @Test("an unreadable blocklist is missing or damaged, whatever the rules are")
    func anUnreadableFileIsMissingOrDamaged() {
        for rules in allRules {
            #expect(BlocklistStatus(blocklist: .unreadable, rules: rules) == .missingOrDamaged)
        }
    }

    @Test("an unconfirmed blocklist is not confirmed, whatever the rules are")
    func anUnconfirmedFileIsNotConfirmed() {
        for rules in allRules {
            #expect(BlocklistStatus(blocklist: .unconfirmed, rules: rules) == .notConfirmed)
        }
    }

    @Test("a confirmed blocklist is confirmed")
    func aConfirmedFileIsConfirmed() {
        #expect(BlocklistStatus(blocklist: .confirmed(.draft), rules: .missing) == .confirmed(.draft))
    }

    @Test("a blocklist deleted after use is missing or damaged")
    func aDeletedBlocklistAfterUseShowsMissingOrDamaged() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try RuleFile.saveRules([], in: root)
        try RuleFile.confirmBlocklist(in: root, at: Date(timeIntervalSince1970: 1_796_379_000))
        try FileManager.default.removeItem(at: root.appending(path: RuleFile.blocklistFileName))

        let status = BlocklistStatus(blocklist: RuleFile.loadBlocklist(in: root), rules: RuleFile.loadRules(in: root))
        #expect(status == .missingOrDamaged)
    }

    @Test("a corrupt blocklist is missing or damaged")
    func aCorruptBlocklistShowsMissingOrDamaged() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try Data("{".utf8).write(to: root.appending(path: RuleFile.blocklistFileName))

        let status = BlocklistStatus(blocklist: RuleFile.loadBlocklist(in: root), rules: RuleFile.loadRules(in: root))
        #expect(status == .missingOrDamaged)
    }
}
