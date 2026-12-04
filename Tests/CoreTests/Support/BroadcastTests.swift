import Testing
@testable import AgentMonitorCore

@Suite("Broadcast", .timeLimit(.minutes(1)))
struct BroadcastTests {
    @Test("two subscribers receive the same elements in order and both finish")
    func twoSubscribersReceiveTheSameElements() async {
        let broadcast = Broadcast<Int>()
        let first = broadcast.subscribe()
        let second = broadcast.subscribe()
        for value in 1...3 {
            broadcast.yield(value)
        }
        broadcast.finish()
        var firstValues: [Int] = []
        for await value in first {
            firstValues.append(value)
        }
        var secondValues: [Int] = []
        for await value in second {
            secondValues.append(value)
        }
        #expect(firstValues == [1, 2, 3])
        #expect(secondValues == [1, 2, 3])
    }

    @Test("a late subscriber gets only later elements, and a subscriber after finish ends at once")
    func lateSubscriberGetsOnlyNewElements() async {
        let broadcast = Broadcast<String>()
        let early = broadcast.subscribe()
        broadcast.yield("before")
        let late = broadcast.subscribe()
        broadcast.yield("after")
        broadcast.finish()
        let afterFinish = broadcast.subscribe()
        var lateValues: [String] = []
        for await value in late {
            lateValues.append(value)
        }
        var earlyValues: [String] = []
        for await value in early {
            earlyValues.append(value)
        }
        var finishedValues: [String] = []
        for await value in afterFinish {
            finishedValues.append(value)
        }
        #expect(earlyValues == ["before", "after"])
        #expect(lateValues == ["after"])
        #expect(finishedValues.isEmpty)
    }
}
