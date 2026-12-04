import Synchronization

/// Fans elements out to any number of subscribers. Each subscriber gets its own unbounded `AsyncStream`.
///
/// Late subscribers get only the elements yielded after they subscribed; the session log is the replay source.
/// Elements reach every subscriber in the order `yield` was called. After `finish()`, every stream ends, and
/// a subscriber that subscribes later gets a stream that is already finished.
public final class Broadcast<Element: Sendable>: Sendable {
    private struct State {
        var continuations: [UInt64: AsyncStream<Element>.Continuation] = [:]
        var nextID: UInt64 = 0
        var finished = false
    }

    private let state = Mutex(State())

    public init() {}

    /// A new stream of the elements yielded from now on.
    public func subscribe() -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: .unbounded)
        state.withLock { state in
            guard !state.finished else {
                continuation.finish()
                return
            }
            state.nextID += 1
            let id = state.nextID
            state.continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                self?.remove(id)
            }
        }
        return stream
    }

    /// Delivers `element` to all current subscribers. Ignored after `finish()`.
    public func yield(_ element: Element) {
        state.withLock { state in
            guard !state.finished else { return }
            for continuation in state.continuations.values {
                continuation.yield(element)
            }
        }
    }

    /// Ends all streams. Subscribers still receive the elements that were yielded before.
    public func finish() {
        // The streams are finished outside the lock: finishing one runs its onTermination, which calls `remove`.
        let continuations = state.withLock { state -> [AsyncStream<Element>.Continuation] in
            guard !state.finished else { return [] }
            state.finished = true
            let taken = Array(state.continuations.values)
            state.continuations = [:]
            return taken
        }
        for continuation in continuations {
            continuation.finish()
        }
    }

    private func remove(_ id: UInt64) {
        state.withLock { state in
            _ = state.continuations.removeValue(forKey: id)
        }
    }
}
