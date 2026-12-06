import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct ProjectTrustFileTests {
    private func makeRoot() throws -> (URL, Project) {
        let root = try StorageTestSupport.makeScratchFolder()
        return (root, Project(directory: root))
    }

    @Test("a saved trust is read back, and a missing file is an empty trust")
    func roundTrip() throws {
        let (root, project) = try makeRoot()
        defer { StorageTestSupport.remove(root) }
        #expect(try ProjectTrustFile.load(root: root) == ProjectTrust())
        var trust = ProjectTrust()
        trust.approve("abc123", for: project)
        try ProjectTrustFile.save(trust, root: root)
        let loaded = try ProjectTrustFile.load(root: root)
        #expect(loaded.isTrusted("abc123", for: project))
        #expect(try StorageTestSupport.permissions(of: root.path(percentEncoded: false) + "/project-trust.json") == 0o600)
    }

    @Test("a corrupt trust file throws instead of trusting nothing silently")
    func corruptFileThrows() throws {
        let (root, _) = try makeRoot()
        defer { StorageTestSupport.remove(root) }
        try "{ not json".write(toFile: root.path(percentEncoded: false) + "/project-trust.json", atomically: true, encoding: .utf8)
        #expect(throws: StorageError.self) {
            _ = try ProjectTrustFile.load(root: root)
        }
    }
}
