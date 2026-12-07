import Foundation
import Synchronization
@testable import AgentMonitorCore

/// A path resolver that blocks every call until `release()` (B3 tests). It stands in for a hanging network volume.
final class BlockingPathResolver: RulePathResolver {
    private struct State {
        var calls = 0
        var released = false
    }

    private let state = Mutex(State())
    private let answer: String?

    init(answer: String?) {
        self.answer = answer
    }

    var callCount: Int { state.withLock { $0.calls } }

    func release() {
        state.withLock { $0.released = true }
    }

    func relativePath(_ filePath: String, root: String) -> String? {
        state.withLock { $0.calls += 1 }
        while !state.withLock({ $0.released }) {
            Thread.sleep(forTimeInterval: 0.001)
        }
        return answer
    }
}
