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
        let value: Int = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            Task {
                let flags = await withTaskGroup(of: Bool.self) { group -> [Bool] in
                    for index in 0..<20 {
                        group.addTask { once.resume(returning: index) }
                    }
                    var collected: [Bool] = []
                    for await flag in group { collected.append(flag) }
                    return collected
                }
                #expect(flags.filter { $0 }.count == 1)
            }
        }
        #expect((0..<20).contains(value))
    }
}
