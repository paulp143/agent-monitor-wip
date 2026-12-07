import Foundation

/// Limits and constants of the agent control protocol (D17). The wire format is documented in
/// `docs/spec/agent-control.md`.
public enum ControlProtocol {
    public static let version = 1
    public static let maxRequestBytes = 512 * 1024
    public static let maxResponseBytes = 16 * 1024 * 1024
    public static let maxTextBytes = 64 * 1024
    public static let maxNameCharacters = 120
    /// Bytes, not characters: combining marks add no grapheme cluster but do add bytes to the sidebar layout.
    public static let maxNameBytes = 480
    public static let defaultTail = 200
    public static let tailRange = 1...1000
}

/// One request of the control channel. A request has exactly the keys of its command (see `ControlCoding`).
public enum ControlRequest: Sendable, Hashable {
    case list
    case start(ControlStart)
    case read(ControlRead)
    case send(ControlSend)
}

public struct ControlStart: Sendable, Hashable {
    public var project: String
    public var name: String?
    public var model: ClaudeModel?

    public init(project: String, name: String? = nil, model: ClaudeModel? = nil) {
        self.project = project
        self.name = name
        self.model = model
    }
}

public struct ControlRead: Sendable, Hashable {
    public var session: SessionID
    public var tail: Int
    public var includeAll: Bool

    public init(session: SessionID, tail: Int = ControlProtocol.defaultTail, includeAll: Bool = false) {
        self.session = session
        self.tail = tail
        self.includeAll = includeAll
    }
}

public struct ControlSend: Sendable, Hashable {
    public var session: SessionID
    public var text: String

    public init(session: SessionID, text: String) {
        self.session = session
        self.text = text
    }
}

/// Error codes of the control channel. Each code maps to one exit code of `Sylvr ctl` (see `exitCode`).
public enum ControlErrorCode: String, Sendable, Hashable, Codable, CaseIterable {
    case badRequest, unsupportedVersion, unknownCommand, invalidProject, invalidModel, invalidName, emptyText, textTooLong
    case appNotRunning, unknownSession, sessionBusy, notResumable
    case protectedProject, selfTarget, rateLimited, crossProject
    case serverBusy, timeout, protocolError, storage, agent, internalError

    /// The exit code of `Sylvr ctl` for this error (table in `docs/spec/agent-control.md`).
    public var exitCode: Int32 {
        switch self {
        case .storage, .agent, .internalError, .timeout, .protocolError, .serverBusy:
            1
        case .badRequest, .unsupportedVersion, .unknownCommand, .invalidProject, .invalidModel, .invalidName,
             .emptyText, .textTooLong:
            2
        case .appNotRunning:
            3
        case .unknownSession:
            4
        case .sessionBusy, .notResumable:
            5
        case .protectedProject, .selfTarget, .rateLimited, .crossProject:
            6
        }
    }
}

public struct ControlError: Error, Sendable, Hashable, Codable {
    public var code: ControlErrorCode
    public var message: String

    public init(_ code: ControlErrorCode, _ message: String) {
        self.code = code
        self.message = message
    }
}

/// Encoding and decoding of the control envelopes. One request or response is one JSON object plus a newline.
public enum ControlCoding {
    /// Decodes one request line. Every failure is a `ControlError`; the handler is never called for a bad request.
    public static func decodeRequest(_ line: Data) throws(ControlError) -> ControlRequest {
        var body = line
        if body.last == 0x0A { body.removeLast() }
        guard body.count <= ControlProtocol.maxRequestBytes else {
            throw ControlError(.badRequest, "The request is larger than \(ControlProtocol.maxRequestBytes) bytes.")
        }
        let value: JSONValue
        do {
            value = try JSONValue(parsing: body)
        } catch {
            throw ControlError(.badRequest, "The request is not a JSON object.")
        }
        guard case .object(let fields) = value else {
            throw ControlError(.badRequest, "The request is not a JSON object.")
        }
        guard let versionValue = fields["v"] else {
            throw ControlError(.badRequest, "The request has no version.")
        }
        guard case .integer(let version) = versionValue else {
            throw ControlError(.badRequest, "The version must be an integer.")
        }
        guard version == Int64(ControlProtocol.version) else {
            throw ControlError(.unsupportedVersion, "Protocol version \(version) is not supported.")
        }
        guard let command = fields["command"]?.stringValue else {
            throw ControlError(.badRequest, "The request has no command.")
        }
        let allowed: Set<String>
        switch command {
        case "list": allowed = ["v", "command"]
        case "start": allowed = ["v", "command", "project", "name", "model"]
        case "read": allowed = ["v", "command", "session", "tail", "all"]
        case "send": allowed = ["v", "command", "session", "text"]
        default: throw ControlError(.unknownCommand, "The command \"\(command)\" is not known.")
        }
        if let extra = fields.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw ControlError(.badRequest, "The key \"\(extra)\" is not allowed for \(command).")
        }
        switch command {
        case "list":
            return .list
        case "start":
            return .start(ControlStart(
                project: try requiredString(fields, "project"),
                name: try optionalString(fields, "name"),
                model: try optionalModel(fields)))
        case "read":
            return .read(ControlRead(
                session: try requiredSession(fields),
                tail: try optionalTail(fields),
                includeAll: try optionalBool(fields, "all") ?? false))
        default:
            return .send(ControlSend(
                session: try requiredSession(fields),
                text: try requiredString(fields, "text")))
        }
    }

    /// Encodes one request as one line with a trailing newline, keys sorted.
    public static func encodeRequest(_ request: ControlRequest) -> Data {
        var fields: [String: JSONValue] = ["v": .integer(Int64(ControlProtocol.version))]
        switch request {
        case .list:
            fields["command"] = .string("list")
        case .start(let start):
            fields["command"] = .string("start")
            fields["project"] = .string(start.project)
            if let name = start.name { fields["name"] = .string(name) }
            if let model = start.model { fields["model"] = .string(model.rawValue) }
        case .read(let read):
            fields["command"] = .string("read")
            fields["session"] = .string(read.session.description)
            fields["tail"] = .integer(Int64(read.tail))
            fields["all"] = .bool(read.includeAll)
        case .send(let send):
            fields["command"] = .string("send")
            fields["session"] = .string(send.session.description)
            fields["text"] = .string(send.text)
        }
        return encodeLine(.object(fields))
    }

    /// One value as one line with a trailing newline (sorted keys, no pretty printing).
    static func encodeLine(_ value: JSONValue) -> Data {
        var data = (try? PersistenceCoding.makeEncoder().encode(value)) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }

    // MARK: - Field helpers

    private static func requiredString(_ fields: [String: JSONValue], _ key: String) throws(ControlError) -> String {
        guard let value = fields[key] else {
            throw ControlError(.badRequest, "The key \"\(key)\" is missing.")
        }
        guard let text = value.stringValue else {
            throw ControlError(.badRequest, "The key \"\(key)\" must be a string.")
        }
        return text
    }

    private static func optionalString(_ fields: [String: JSONValue], _ key: String) throws(ControlError) -> String? {
        guard fields[key] != nil else { return nil }
        return try requiredString(fields, key)
    }

    private static func optionalBool(_ fields: [String: JSONValue], _ key: String) throws(ControlError) -> Bool? {
        guard let value = fields[key] else { return nil }
        guard let flag = value.boolValue else {
            throw ControlError(.badRequest, "The key \"\(key)\" must be true or false.")
        }
        return flag
    }

    private static func optionalModel(_ fields: [String: JSONValue]) throws(ControlError) -> ClaudeModel? {
        guard let raw = try optionalString(fields, "model") else { return nil }
        guard let model = ClaudeModel(rawValue: raw) else {
            throw ControlError(.invalidModel, "The model must be one of opus, sonnet or haiku.")
        }
        return model
    }

    private static func requiredSession(_ fields: [String: JSONValue]) throws(ControlError) -> SessionID {
        let text = try requiredString(fields, "session")
        guard let uuid = UUID(uuidString: text) else {
            throw ControlError(.badRequest, "The session id is not a UUID.")
        }
        return SessionID(uuid: uuid)
    }

    private static func optionalTail(_ fields: [String: JSONValue]) throws(ControlError) -> Int {
        guard let value = fields["tail"] else { return ControlProtocol.defaultTail }
        guard case .integer(let number) = value, ControlProtocol.tailRange.contains(Int(clamping: number)) else {
            throw ControlError(.badRequest, "The tail must be a whole number from 1 to 1000.")
        }
        return Int(number)
    }
}
