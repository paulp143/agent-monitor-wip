import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("PosixSpawn")
struct PosixSpawnTests {
    @Test("a failing strdup throws systemCallFailed(strdup) and releases earlier copies")
    func failingStrdupReleasesEarlierCopies() {
        var duplicateCalls = 0
        var copies: [UnsafeMutablePointer<CChar>] = []
        var released: [UnsafeMutablePointer<CChar>] = []
        #expect(throws: ProcessLaunchError.systemCallFailed(call: "strdup", errno: ENOMEM)) {
            try PosixSpawn.duplicateCStrings(["first", "second", "third"], using: { value in
                duplicateCalls += 1
                guard duplicateCalls < 3 else { return nil }
                let copy = strdup(value)
                if let copy { copies.append(copy) }
                return copy
            }, release: { pointer in
                released.append(pointer)
                free(pointer)
            })
        }
        #expect(duplicateCalls == 3)
        #expect(copies.count == 2)
        #expect(released == copies)
    }

    @Test("successful duplication returns the copies in order with a trailing nil, and releases nothing")
    func successfulDuplicationKeepsOrder() throws {
        var released = 0
        let pointers = try PosixSpawn.duplicateCStrings(["/bin/echo", "hi"], using: { strdup($0) }, release: { pointer in
            released += 1
            free(pointer)
        })
        defer { pointers.forEach { free($0) } }
        #expect(pointers.count == 3)
        #expect(pointers.last! == nil)
        #expect(String(cString: try #require(pointers[0])) == "/bin/echo")
        #expect(String(cString: try #require(pointers[1])) == "hi")
        #expect(released == 0)
    }
}
