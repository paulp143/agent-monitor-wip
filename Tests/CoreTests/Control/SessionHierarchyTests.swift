import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("SessionHierarchy", .timeLimit(.minutes(1)))
struct SessionHierarchyTests {
    private let epoch = Date(timeIntervalSince1970: 1_796_379_330)

    /// A snapshot with a name, a project path and, for a session started through the control channel, its caller.
    private func snapshot(_ name: String, project: String = "/p", caller: SessionID? = nil,
                          id: SessionID = SessionID(), createdAt: Date? = nil) -> SessionSnapshot {
        let metadata = SessionMetadata(
            id: id, name: name,
            project: Project(directory: URL(filePath: project, directoryHint: .isDirectory)),
            agentKind: .claude, createdAt: createdAt ?? epoch,
            control: caller.map { ControlOrigin(callerSession: $0) }
        )
        return SessionSnapshot(metadata: metadata, status: .idle, pendingRequests: [],
                               usedFallbackShell: false, hasLiveProcess: false)
    }

    /// The names in sidebar order with their depth, for compact assertions.
    private func shape(_ nodes: [SessionTreeNode]) -> [String] {
        nodes.map { String(repeating: "  ", count: $0.depth) + $0.snapshot.metadata.name }
    }

    @Test("children follow their parent, indented")
    func childrenFollowParent() {
        let parent = snapshot("Plan")
        let child = snapshot("Build", caller: parent.id)
        let other = snapshot("Review")

        let nodes = SessionHierarchy.ordered([parent, other, child])

        #expect(shape(nodes) == ["Plan", "  Build", "Review"])
        #expect(nodes.first { $0.depth == 1 }?.parentName == "Plan")
    }

    @Test("an unknown caller stays at the top level")
    func unknownCallerTopLevel() {
        let orphan = snapshot("Orphan", caller: SessionID())

        #expect(shape(SessionHierarchy.ordered([orphan])) == ["Orphan"])
    }

    @Test("a caller in another project stays at the top level")
    func otherProjectTopLevel() {
        let parent = snapshot("Plan", project: "/p")
        let child = snapshot("Build", project: "/q", caller: parent.id)

        #expect(shape(SessionHierarchy.ordered([parent, child])) == ["Plan", "Build"])
    }

    @Test("a child of a child is shown one level deep, under its top-level parent")
    func grandchildOneLevelDeep() {
        let root = snapshot("Root")
        // Children are ordered by creation time, so the times make the order of the two children fixed.
        let child = snapshot("Child", caller: root.id, createdAt: epoch.addingTimeInterval(1))
        let grandchild = snapshot("Grand", caller: child.id, createdAt: epoch.addingTimeInterval(2))

        let nodes = SessionHierarchy.ordered([root, child, grandchild])

        #expect(shape(nodes) == ["Root", "  Child", "  Grand"])
        #expect(nodes.last?.parentName == "Child")
    }

    @Test("top-level order is unchanged")
    func topLevelOrderUnchanged() {
        let first = snapshot("A")
        let second = snapshot("B")
        let third = snapshot("C")

        #expect(shape(SessionHierarchy.ordered([second, third, first])) == ["B", "C", "A"])
    }

    @Test("a cycle of callers does not drop any session")
    func cycleKeepsEverySession() {
        let a = SessionID()
        let b = SessionID()
        let first = snapshot("A", caller: b, id: a)
        let second = snapshot("B", caller: a, id: b)

        let nodes = SessionHierarchy.ordered([first, second])

        #expect(nodes.count == 2)
        #expect(Set(nodes.map { $0.snapshot.id }) == [a, b])
    }
}
