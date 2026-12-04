import Foundation

/// One stored record: a line in the session JSONL (D6). Keys: `v`, `ts`, `event`.
public struct AgentEventRecord: Sendable, Hashable, Codable {
    public static let currentVersion = 1

    /// Format version, key `v`.
    public var version: Int
    /// Receive time in the app, key `ts`.
    public var timestamp: Date
    /// The event, key `event`.
    public var event: AgentEvent

    public init(timestamp: Date, event: AgentEvent, version: Int = AgentEventRecord.currentVersion) {
        self.version = version
        self.timestamp = timestamp
        self.event = event
    }

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case timestamp = "ts"
        case event
    }
}

/// JSONL lines for the session log. One record is one line.
public enum EventLogCoding {
    /// One JSONL line without the trailing newline. Throws if the encoded line would contain a `0x0A` byte.
    public static func encodeLine(_ record: AgentEventRecord) throws -> Data {
        let data = try PersistenceCoding.makeEncoder().encode(record)
        guard !data.contains(0x0A) else {
            throw EncodingError.invalidValue(
                record,
                EncodingError.Context(codingPath: [], debugDescription: "A record must fit on one line")
            )
        }
        return data
    }

    /// Decodes one line. Throws `DecodingError` unless the line is an object with `v`, `ts` and an `event` object.
    /// A version above `AgentEventRecord.currentVersion` is decoded best effort: unknown parts become `.unknown`.
    public static func decodeLine(_ line: Data) throws -> AgentEventRecord {
        try PersistenceCoding.makeDecoder().decode(AgentEventRecord.self, from: line)
    }
}
