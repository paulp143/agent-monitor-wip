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

/// Where the next older window of a chat ends, and how many older windows are loaded (#8). The tail plus
/// `maxOlderWindows` windows of 16 MiB keep a chat under 64 MiB of log.
public struct OlderLogCursor: Sendable, Hashable {
    public static let maxOlderWindows = 3
    public let offset: Int
    public let olderWindows: Int

    public init(offset: Int, olderWindows: Int) {
        self.offset = offset
        self.olderWindows = olderWindows
    }

    /// nil unless the tail was cut and holds records.
    public init?(tail: SessionLogContents) {
        guard tail.truncatedHead, tail.headOffset > 0, !tail.records.isEmpty else { return nil }
        self.init(offset: tail.headOffset, olderWindows: 0)
    }

    public var canLoadMore: Bool { offset > 0 && olderWindows < Self.maxOlderWindows }

    /// The cursor after `window`; nil when the window reached the start of the log.
    public func advanced(by window: SessionLogWindow) -> OlderLogCursor? {
        window.start > 0 ? OlderLogCursor(offset: window.start, olderWindows: olderWindows + 1) : nil
    }
}
