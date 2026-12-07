/// Complete lines of a session log in `[start, end)`, read before an offset (#8).
public struct SessionLogWindow: Sendable, Hashable {
    public var records: [AgentEventRecord]
    public var skippedLines: Int
    /// Offset of the first line in the window: the cursor for the next older window.
    public var start: Int
    public var end: Int
    public var hasOlder: Bool { start > 0 }

    public init(records: [AgentEventRecord], skippedLines: Int, start: Int, end: Int) {
        self.records = records
        self.skippedLines = skippedLines
        self.start = start
        self.end = end
    }
}
