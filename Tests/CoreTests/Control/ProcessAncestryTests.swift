import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ProcessAncestry", .timeLimit(.minutes(1)), .reapsChildProcesses)
struct ProcessAncestryTests {
    @Test("the chain starts with the pid and contains the parent")
    func chainStartsWithPidAndParent() {
        let chain = ProcessAncestry.chain(from: getpid())
        #expect(chain.first == getpid())
        // The parent of the test process is not init, so it is part of the chain.
        #expect(getppid() <= 1 || chain.contains(getppid()))
    }

    @Test("a child's chain contains the test process")
    func childChainContainsTestProcess() throws {
        let child = try ProcessTestSupport.shell("sleep 5")
        let chain = ProcessAncestry.chain(from: child.pid)
        #expect(chain.first == child.pid)
        #expect(chain.contains(getpid()))
    }

    @Test("an unknown pid gives only itself")
    func unknownPidGivesItself() {
        #expect(ProcessAncestry.chain(from: 2_000_000) == [2_000_000])
    }
}
