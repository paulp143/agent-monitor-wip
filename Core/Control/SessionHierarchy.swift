import Foundation

/// One row of the sidebar: a session, its depth (0 top level, 1 started by another session) and the name of the
/// session that started it.
public struct SessionTreeNode: Sendable, Hashable {
    public let snapshot: SessionSnapshot
    public let depth: Int
    public let parentName: String?

    public init(snapshot: SessionSnapshot, depth: Int, parentName: String?) {
        self.snapshot = snapshot
        self.depth = depth
        self.parentName = parentName
    }
}

/// Orders sessions for the sidebar (Q4): a session started through the control channel follows the session that
/// started it, one level deeper, as a subagent does. Nothing is lost: the order is total over the input.
public enum SessionHierarchy {
    /// The sidebar order of `snapshots`. A caller that is not in the list, or lives in another project, leaves the
    /// session at the top level. Nesting stops at depth 1: a session started by a child is shown under the top-level
    /// session it descends from. Top-level sessions keep their input order.
    public static func ordered(_ snapshots: [SessionSnapshot]) -> [SessionTreeNode] {
        let byID = Dictionary(snapshots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        /// The session that started `snapshot`, when it is in the list and in the same project.
        func caller(of snapshot: SessionSnapshot) -> SessionSnapshot? {
            guard let id = snapshot.metadata.control?.callerSession, id != snapshot.id,
                  let parent = byID[id], parent.metadata.project.path == snapshot.metadata.project.path else {
                return nil
            }
            return parent
        }

        /// The top-level session of `snapshot`. A cycle of callers ends where the walk first repeats a session.
        func root(of snapshot: SessionSnapshot) -> SessionSnapshot {
            var current = snapshot
            var visited: Set<SessionID> = [current.id]
            while let parent = caller(of: current), !visited.contains(parent.id) {
                visited.insert(parent.id)
                current = parent
            }
            return current
        }

        let tops = snapshots.filter { caller(of: $0) == nil || root(of: $0).id == $0.id }
        var nodes: [SessionTreeNode] = []
        var placed: Set<SessionID> = []
        for top in tops where !placed.contains(top.id) {
            nodes.append(SessionTreeNode(snapshot: top, depth: 0, parentName: nil))
            placed.insert(top.id)
            let children = snapshots
                .filter { !placed.contains($0.id) && root(of: $0).id == top.id }
                .sorted { lhs, rhs in
                    if lhs.metadata.createdAt != rhs.metadata.createdAt {
                        return lhs.metadata.createdAt < rhs.metadata.createdAt
                    }
                    return lhs.id.description < rhs.id.description
                }
            for child in children {
                nodes.append(SessionTreeNode(snapshot: child, depth: 1, parentName: caller(of: child)?.metadata.name))
                placed.insert(child.id)
            }
        }
        // Sessions that a cycle left out of every top-level group are kept, at the top level, so none is dropped.
        for snapshot in snapshots where !placed.contains(snapshot.id) {
            nodes.append(SessionTreeNode(snapshot: snapshot, depth: 0, parentName: nil))
            placed.insert(snapshot.id)
        }
        return nodes
    }
}
