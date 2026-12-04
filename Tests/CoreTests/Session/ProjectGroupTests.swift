import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ProjectGroup")
struct ProjectGroupTests {
    private func snapshot(_ project: Project, createdAt: TimeInterval) -> SessionSnapshot {
        SessionSnapshot(
            metadata: SessionMetadata(project: project, agentKind: .claude, createdAt: Date(timeIntervalSince1970: createdAt)),
            status: .idle,
            pendingRequests: [],
            usedFallbackShell: false,
            hasLiveProcess: true
        )
    }

    @Test("a symlink and its target are one group")
    func symlinkIsSameGroup() throws {
        let scratch = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(scratch) }
        let target = scratch.appending(path: "x", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let alias = scratch.appending(path: "alias", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)

        let groups = ProjectGroup.group([
            snapshot(Project(directory: target), createdAt: 1),
            snapshot(Project(directory: alias), createdAt: 2),
        ])

        #expect(groups.count == 1)
        #expect(groups.first?.sessions.count == 2)
    }

    @Test("sessions are sorted newest first")
    func newestFirst() throws {
        let scratch = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(scratch) }
        let project = Project(directory: scratch)
        let old = snapshot(project, createdAt: 10)
        let new = snapshot(project, createdAt: 20)

        let groups = ProjectGroup.group([old, new])

        #expect(groups.first?.sessions.map(\.id) == [new.id, old.id])
    }
}
