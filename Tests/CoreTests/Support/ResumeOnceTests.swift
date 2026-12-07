import Dispatch
import Synchronization
import Testing
@testable import AgentMonitorCore

@Suite struct ResumeOnceTests {
    @Test("the first resume wins and reports true, a second one reports false")
    func theFirstResumeWins() async {
        let value: Int = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            #expect(once.resume(returning: 1) == true)
            #expect(once.resume(returning: 2) == false)
        }
        #expect(value == 1)
    }

    @Test("concurrent resumes: exactly one caller wins, and the continuation gets its value")
    func concurrentResumesResumeExactlyOnce() async {
        // The calls finish before the continuation returns (concurrentPerform blocks), so the flags are complete
        // when the await returns and the assertions below cannot run after the test has ended.
        let flags = Mutex<[Bool]>([])
        let value: Int = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            DispatchQueue.concurrentPerform(iterations: 20) { index in
                let won = once.resume(returning: index)
                flags.withLock { $0.append(won) }
            }
        }
        let collected = flags.withLock { $0 }
        #expect(collected.count == 20)
        #expect(collected.filter { $0 }.count == 1)
        #expect((0..<20).contains(value))
    }
}
