import Foundation
import Synchronization

/// Error of the rule book (S7).
public enum RuleBookError: Error, Sendable, Hashable {
    /// The rule does not fit its tool (D15: Bash, Read and Edit need a pattern, name-only tools have none), the pattern
    /// is invalid, or a Bash pattern is compound.
    case invalidRule
    case storage(StorageError)
}

/// The rules and the blocklist of the app, read from the storage root and kept in memory (S7). `evaluate` is
/// synchronous and runs no I/O apart from the path resolver. The async `evaluate(_:context:within:)` runs the same
/// evaluation on a serial queue with a time limit, so the session store does not block on a hanging volume (B3).
public final class RuleBook: Sendable {
    private struct Snapshot: Sendable {
        var rules: RuleFile.RulesState
        var blocklist: RuleFile.BlocklistState
        var enabled: Bool
    }

    private let root: URL
    private let snapshot: Mutex<Snapshot>
    /// Requests that name the storage root or a rule file always ask (B2).
    private let storageGuard: RuleStorageGuard
    /// Serial: evaluations of one book run one after another, so a hanging volume cannot start more threads (B3).
    private let evaluationQueue = DispatchQueue(label: "agent-monitor-whip.rules.evaluate", qos: .userInitiated)
    /// Admitted evaluations not yet finished (queued or running). Past `maxPendingEvaluations` requests ask at once.
    private let pendingEvaluations = Mutex(0)
    static let maxPendingEvaluations = 16

    /// Loads both files. A missing or unreadable file gives no rules, or an unconfirmed blocklist (fail closed).
    public init(root: URL, home: String = NSHomeDirectory()) {
        self.root = root
        self.snapshot = Mutex(Self.load(root))
        self.storageGuard = RuleStorageGuard(storageRoot: root, home: home)
    }

    /// Invalid rules are dropped on load, so they never match (S7 F6). Errors carry file names only.
    private static func load(_ root: URL) -> Snapshot {
        var rules = RuleFile.loadRules(in: root)
        if case .loaded(let loaded) = rules {
            rules = .loaded(loaded.filter(isValid))
        }
        return Snapshot(rules: rules, blocklist: RuleFile.loadBlocklist(in: root),
                        enabled: RuleFile.loadRulesEnabled(in: root))
    }

    /// Reads both files again. The session store calls it at the start of every session. The read happens under the
    /// lock, so a reload sees the full old state or the full new state, and a delete or switch cannot be undone by a
    /// reload that read the file before it.
    public func reload() {
        snapshot.withLock { $0 = Self.load(root) }
    }

    public var rulesState: RuleFile.RulesState { snapshot.withLock { $0.rules } }
    public var blocklistState: RuleFile.BlocklistState { snapshot.withLock { $0.blocklist } }
    /// The switch "Automatische Regeln aktiv" (OPEN-3). Off means no request is answered automatically.
    public var isEnabled: Bool { snapshot.withLock { $0.enabled } }

    /// The verdict for a permission request. Without loaded rules or a confirmed blocklist, every request asks.
    public func evaluate(_ request: PermissionRequest, context: RuleContext) -> RuleVerdict {
        // Only the snapshot is copied under the lock. The path resolution (realpath, lstat) runs outside it, so a
        // hanging volume blocks this call and not the other users of the rule book.
        let state = snapshot.withLock { $0 }
        var rules: [AutoRule] = []
        if state.enabled, case .loaded(let loaded) = state.rules {
            rules = loaded
        }
        var blocklist: Blocklist?
        if case .confirmed(let confirmed) = state.blocklist {
            blocklist = confirmed
        }
        return RuleEngine.evaluate(request, context: context, rules: rules, blocklist: blocklist,
                                   storageGuard: storageGuard)
    }

    /// Evaluates on the rule book's serial queue, off the caller's actor (B3). After `timeout` the verdict is
    /// `.ask(.evaluationTimedOut)`. The evaluation is not cancelled: its late result is dropped. A hanging volume makes
    /// later evaluations queue and time out too, and they ask; they never allow.
    public func evaluate(_ request: PermissionRequest, context: RuleContext, within timeout: Duration) async -> RuleVerdict {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            // A dispatch timer, not a Task: the timer must fire while the cooperative pool is busy (a Task timer was late
            // on a loaded CI runner). It is not cancelled: a timer that fires after the evaluation finished resumes nothing.
            let components = timeout.components
            let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) {
                once.resume(returning: .ask(.evaluationTimedOut))
            }
            // Queued evaluations are bounded. Past the bound a request asks at once and is not queued, so a hanging volume
            // cannot pile up blocks (B3). The queue drains as soon as the hung call returns.
            let admitted = pendingEvaluations.withLock { pending -> Bool in
                guard pending < Self.maxPendingEvaluations else { return false }
                pending += 1
                return true
            }
            guard admitted else {
                once.resume(returning: .ask(.evaluationTimedOut))
                return
            }
            evaluationQueue.async {
                once.resume(returning: self.evaluate(request, context: context))
                self.pendingEvaluations.withLock { $0 -= 1 }
            }
        }
    }

    /// Evaluations admitted to the queue and not yet finished.
    var pendingEvaluationCount: Int { pendingEvaluations.withLock { $0 } }

    /// Saves a rule and makes it active. Refused if the rule is invalid, or if the rules file exists but cannot be read.
    public func add(_ rule: AutoRule) throws(RuleBookError) {
        guard Self.isValid(rule) else { throw .invalidRule }
        try snapshot.withLock { state throws(RuleBookError) in
            let existing = try Self.rules(of: state)
            do throws(StorageError) {
                try RuleFile.saveRules(existing + [rule], enabled: state.enabled, in: root)
            } catch {
                throw .storage(error)
            }
            state.rules = .loaded(existing + [rule])
        }
    }

    /// Deletes the rule with this id. Requests that match it ask again. A missing id changes nothing.
    public func delete(ruleId: String) throws(RuleBookError) {
        try snapshot.withLock { state throws(RuleBookError) in
            let existing = try Self.rules(of: state)
            let remaining = existing.filter { $0.id != ruleId }
            guard remaining.count != existing.count else { return }
            do throws(StorageError) {
                try RuleFile.saveRules(remaining, enabled: state.enabled, in: root)
            } catch {
                throw .storage(error)
            }
            state.rules = .loaded(remaining)
        }
    }

    /// Turns the rules on or off. Off keeps the rules in the file, and no request is answered automatically.
    public func setEnabled(_ enabled: Bool) throws(RuleBookError) {
        try snapshot.withLock { state throws(RuleBookError) in
            let existing = try Self.rules(of: state)
            do throws(StorageError) {
                try RuleFile.saveRules(existing, enabled: enabled, in: root)
            } catch {
                throw .storage(error)
            }
            state.enabled = enabled
        }
    }

    /// Confirms the current blocklist draft. Rules apply from then on.
    public func confirmBlocklist(at date: Date = Date()) throws(RuleBookError) {
        try snapshot.withLock { state throws(RuleBookError) in
            do throws(StorageError) {
                try RuleFile.confirmBlocklist(in: root, at: date)
            } catch {
                throw .storage(error)
            }
            state.blocklist = RuleFile.loadBlocklist(in: root)
        }
    }

    /// The rules in force. A missing file has none; an unreadable file is never overwritten.
    private static func rules(of state: Snapshot) throws(RuleBookError) -> [AutoRule] {
        switch state.rules {
        case .missing:
            return []
        case .loaded(let rules):
            return rules
        case .unreadable:
            throw .storage(.unreadableFile(path: "rules.json"))
        }
    }

    /// A rule must fit its tool (D15): Bash, Read and Edit need a valid pattern, the name-only tools none. A Bash pattern
    /// is never compound, because a compound command never matches (S7 plan §4).
    static func isValid(_ rule: AutoRule) -> Bool {
        switch rule.toolName {
        case "Bash":
            guard let pattern = rule.pattern, !CommandShape.isCompound(pattern) else { return false }
            return RuleGlob(pattern: pattern, mode: .command) != nil
        case "Read", "Edit":
            guard let pattern = rule.pattern else { return false }
            return RuleGlob(pattern: pattern, mode: .path) != nil
        case "Task", "TodoWrite", "BashOutput":
            return rule.pattern == nil
        default:
            return false
        }
    }
}
