import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct RuleStorageGuardTests {
    /// A scratch folder with a storage root `agent-monitor-whip` inside it, and the guard for that root.
    private func makeGuard() throws -> (base: URL, root: URL, guardian: RuleStorageGuard) {
        let base = try StorageTestSupport.makeScratchFolder()
        let root = base.appending(path: "agent-monitor-whip", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (base, root, RuleStorageGuard(storageRoot: root, home: base.path(percentEncoded: false)))
    }

    private func rootPath(_ root: URL) -> String {
        root.path(percentEncoded: false)
    }

    @Test("the absolute root is named")
    func theAbsoluteRootIsNamed() throws {
        let (base, root, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        #expect(guardian.names("cp x \(rootPath(root))/rules.json"))
        #expect(guardian.names("ls \(rootPath(root))"))
    }

    @Test("the data volume alias is named")
    func theDataVolumeAliasIsNamed() throws {
        let (base, root, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        let canonical = Project(directory: root).path
        #expect(guardian.names("cat /System/Volumes/Data\(canonical)/sessions/a.json"))
    }

    @Test("the private alias of a temporary folder is named")
    func thePrivateAliasIsNamed() throws {
        let (base, root, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        let canonical = Project(directory: root).path
        #expect(guardian.names("cat \(canonical)/rules.json"))
        #expect(guardian.names("cat \(rootPath(root))/rules.json"))
    }

    @Test("the home relative form is named")
    func theHomeRelativeFormIsNamed() throws {
        let base = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(base) }
        let root = base.appending(path: "agent-monitor-whip", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let guardian = RuleStorageGuard(storageRoot: root, home: base.path(percentEncoded: false))
        #expect(guardian.names("cat ~/agent-monitor-whip/rules.json") == true)
        #expect(guardian.names("cat ~/other/rules.txt") == false)
    }

    @Test("case is ignored")
    func caseIsIgnored() throws {
        let (base, root, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        #expect(guardian.names("cp x \(rootPath(root).uppercased())/rules.json"))
    }

    @Test("a quoted root with a space is named")
    func aQuotedRootWithASpaceIsNamed() throws {
        let base = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(base) }
        let root = base.appending(path: "Application Support/agent-monitor-whip", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let guardian = RuleStorageGuard(storageRoot: root, home: base.path(percentEncoded: false))
        #expect(guardian.names("cp x \"\(rootPath(root))/rules.json\""))
    }

    @Test("the rule file names are named anywhere")
    func theRuleFileNamesAreNamedAnywhere() throws {
        let (base, _, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        #expect(guardian.names("cp a rules.json"))
        #expect(guardian.names("cp a src/BLOCKLIST.json"))
        #expect(guardian.names("cp a --target=rules.json"))
    }

    @Test("a shell glob that can expand to a rule file is named")
    func aShellGlobThatCanExpandToARuleFileIsNamed() throws {
        let (base, _, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        #expect(guardian.names("cp a r*.json"))
        #expect(guardian.names("cp a *.json"))
        #expect(!guardian.names("cp a *.txt"))
    }

    @Test("a relative path through the root name is named")
    func aRelativePathThroughTheRootNameIsNamed() throws {
        let (base, _, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        #expect(guardian.names("cat ../../agent-monitor-whip/x"))
    }

    @Test("unrelated text is not named")
    func unrelatedTextIsNotNamed() throws {
        let (base, _, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        #expect(!guardian.names("git status"))
        #expect(!guardian.names("cat src/rules.swift"))
    }

    @Test("a file path inside the root is checked too")
    func aFilePathIsCheckedToo() throws {
        let (base, root, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        #expect(guardian.names("\(rootPath(root))/sessions/a.jsonl"))
    }

    @Test("the app settings file is named")
    func theAppSettingsFileIsNamed() throws {
        let (base, _, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        #expect(guardian.names("cat app-settings.json"))
        #expect(guardian.names("cp x ./APP-SETTINGS.JSON"))
        #expect(guardian.names("cat app-*.json"))
    }

    @Test("another settings file is not named")
    func anotherSettingsFileIsNotNamed() throws {
        let (base, _, guardian) = try makeGuard()
        defer { StorageTestSupport.remove(base) }
        #expect(!guardian.names("cat .claude/settings.json"))
    }
}
