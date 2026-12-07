import Foundation

/// The summary of one session as the control channel reports it. It never carries the content of pending requests,
/// only their count.
public struct ControlSessionSummary: Sendable, Hashable, Codable {
    public var id: SessionID
    public var name: String
    public var project: String
    public var projectName: String
    public var status: SessionStatus
    public var canSend: Bool
    public var hasLiveProcess: Bool
    public var pendingRequests: Int
    public var model: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var control: ControlOrigin?

    public init(snapshot: SessionSnapshot) {
        let metadata = snapshot.metadata
        self.id = metadata.id
        self.name = metadata.name
        self.project = metadata.project.path
        self.projectName = metadata.project.displayName
        self.status = snapshot.status
        self.canSend = snapshot.canSend
        self.hasLiveProcess = snapshot.hasLiveProcess
        self.pendingRequests = snapshot.pendingRequests.count
        self.model = metadata.model
        self.createdAt = metadata.createdAt
        self.updatedAt = metadata.updatedAt
        self.control = metadata.control
    }
}

/// Whether the project instructions reached a started session (D16 and D17).
public enum InstructionsUse: String, Sendable, Hashable, Codable {
    case applied, none, notTrusted
}

/// The successful result of one command.
public enum ControlResult: Sendable, Hashable {
    case sessions([ControlSessionSummary])
    case started(session: ControlSessionSummary, instructions: InstructionsUse)
    case records(session: SessionID, records: [AgentEventRecord], truncatedHead: Bool, skippedLines: Int)
    case sent(session: SessionID, resumed: Bool)
}

public enum ControlResponse: Sendable, Hashable {
    case ok(ControlResult)
    case failure(ControlError)
}

extension ControlCoding {
    /// Encodes one response as one line with a trailing newline. A `records` result that does not fit into
    /// `maxResponseBytes` drops its oldest records and sets `truncatedHead`.
    public static func encodeResponse(_ response: ControlResponse) -> Data {
        switch response {
        case .failure(let error):
            return encodeLine(envelope(ok: false, key: "error", value: json(error)))
        case .ok(let result):
            return encodeResult(result)
        }
    }

    /// The error code of a response line, nil for a success. A line that is not an envelope is `protocolError`.
    public static func errorCode(inResponse line: Data) throws(ControlError) -> ControlErrorCode? {
        let protocolError = ControlError(.protocolError, "The response is not a control envelope.")
        guard let value = try? JSONValue(parsing: line), case .object(let fields) = value,
              case .bool(let ok) = fields["ok"] ?? .null else {
            throw protocolError
        }
        if ok { return nil }
        guard let raw = fields["error"]?["code"]?.stringValue, let code = ControlErrorCode(rawValue: raw) else {
            throw protocolError
        }
        return code
    }

    private static func encodeResult(_ result: ControlResult) -> Data {
        switch result {
        case .sessions(let summaries):
            return encodeLine(envelope(ok: true, key: "result", value: .object([
                "sessions": json(summaries),
            ])))
        case .started(let summary, let instructions):
            return encodeLine(envelope(ok: true, key: "result", value: .object([
                "instructions": json(instructions),
                "session": json(summary),
            ])))
        case .sent(let session, let resumed):
            return encodeLine(envelope(ok: true, key: "result", value: .object([
                "resumed": .bool(resumed),
                "session": json(session),
            ])))
        case .records(let session, let records, let truncated, let skipped):
            let fitting = recordsThatFit(session: session, records: records, skipped: skipped)
            return recordsLine(session: session, records: fitting.records, truncated: truncated || fitting.dropped,
                               skipped: skipped)
        }
    }

    /// The largest suffix of `records` whose response fits `maxResponseBytes`, found by binary search.
    private static func recordsThatFit(session: SessionID, records: [AgentEventRecord], skipped: Int)
        -> (records: [AgentEventRecord], dropped: Bool) {
        func fits(_ count: Int) -> Bool {
            let line = recordsLine(session: session, records: Array(records.suffix(count)), truncated: true, skipped: skipped)
            return line.count <= ControlProtocol.maxResponseBytes
        }
        if fits(records.count) { return (records, false) }
        // `fits(0)` holds for any session, so the search always ends with a count that fits.
        var low = 0, high = records.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(middle) { low = middle } else { high = middle - 1 }
        }
        return (Array(records.suffix(low)), true)
    }

    /// One `records` response line, without the size check (the check itself encodes this line).
    private static func recordsLine(session: SessionID, records: [AgentEventRecord], truncated: Bool, skipped: Int) -> Data {
        encodeLine(envelope(ok: true, key: "result", value: .object([
            "records": json(records),
            "session": json(session),
            "skippedLines": .integer(Int64(skipped)),
            "truncatedHead": .bool(truncated),
        ])))
    }

    private static func envelope(ok: Bool, key: String, value: JSONValue) -> JSONValue {
        .object(["v": .integer(Int64(ControlProtocol.version)), "ok": .bool(ok), key: value])
    }

    /// Encodes a value with the persistence coder and reads it back as JSON, so the wire form matches the log form.
    private static func json<T: Encodable>(_ value: T) -> JSONValue {
        guard let data = try? PersistenceCoding.makeEncoder().encode(value),
              let parsed = try? JSONValue(parsing: data) else {
            return .null
        }
        return parsed
    }
}

/// Which records the control channel returns, in log order (D17, `read`).
public enum ControlRecordFilter {
    /// Conversation kinds: what the agent wrote, the tools it used, the requests and the notices. Thinking and stderr
    /// are left out and come with `--all`.
    public static let defaultKinds: Set<String> = [
        "userMessage", "assistantText", "toolCall", "toolResult", "plan", "permissionRequest", "question",
        "requestResolved", "turnEnded", "agentError", "hostNotice", "launchFailed", "processExited", "modelChanged",
    ]

    /// Filters by kind (unless `includeAll`), then keeps the last `tail` records. The last assistant text is always
    /// kept, even when it falls outside the tail, so a reader never loses the answer of the agent (spec: `tail 1`).
    public static func apply(_ records: [AgentEventRecord], tail: Int, includeAll: Bool) -> [AgentEventRecord] {
        let filtered = includeAll ? records : records.filter { defaultKinds.contains($0.event.kind) }
        let windowStart = max(filtered.count - max(tail, 0), 0)
        let answerIndex = includeAll ? nil : filtered.lastIndex(where: { $0.event.kind == "assistantText" })
        return filtered.indices.filter { index in
            index >= windowStart || index == answerIndex
        }.map { filtered[$0] }
    }
}
