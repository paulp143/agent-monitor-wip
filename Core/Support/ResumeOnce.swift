import Synchronization

/// Resumes a continuation once, whichever of several callers gets there first.
final class ResumeOnce<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Value, Never>?>

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = Mutex(continuation)
    }

    /// Resumes with `value` if no call came first. Returns true if this call resumed the continuation.
    @discardableResult
    func resume(returning value: Value) -> Bool {
        let pending = continuation.withLock { stored -> CheckedContinuation<Value, Never>? in
            defer { stored = nil }
            return stored
        }
        guard let pending else { return false }
        pending.resume(returning: value)
        return true
    }
}

extension ResumeOnce where Value == Void {
    @discardableResult
    func resume() -> Bool {
        resume(returning: ())
    }
}
