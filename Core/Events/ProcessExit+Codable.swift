import Foundation

// Persisted forms of the process types from S3. They are written by hand, not synthesized,
// because the stored shape is part of the D6 format and must not depend on the Swift layout.

/// `{"kind":"exited","code":0}`, `{"kind":"signaled","signal":9}` or `{"kind":"unknown","errno":10}`.
extension ProcessTermination: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, code, signal, errnoCode = "errno"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "exited":
            self = .exited(code: try container.decode(Int32.self, forKey: .code))
        case "signaled":
            self = .signaled(signal: try container.decode(Int32.self, forKey: .signal))
        case "unknown":
            self = .unknown(errno: try container.decode(Int32.self, forKey: .errnoCode))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: container, debugDescription: "Unknown termination kind"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .exited(let code):
            try container.encode("exited", forKey: .kind)
            try container.encode(code, forKey: .code)
        case .signaled(let signal):
            try container.encode("signaled", forKey: .kind)
            try container.encode(signal, forKey: .signal)
        case .unknown(let errno):
            try container.encode("unknown", forKey: .kind)
            try container.encode(errno, forKey: .errnoCode)
        }
    }
}

/// Stored by name: `"closeStdin"`, `"interrupt"`, `"terminate"` or `"kill"`.
extension StopStage: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        switch try container.decode(String.self) {
        case "closeStdin": self = .closeStdin
        case "interrupt": self = .interrupt
        case "terminate": self = .terminate
        case "kill": self = .kill
        default:
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown stop stage")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .closeStdin: try container.encode("closeStdin")
        case .interrupt: try container.encode("interrupt")
        case .terminate: try container.encode("terminate")
        case .kill: try container.encode("kill")
        }
    }
}

/// Keys: `termination`, `stopRequested`, and `stopStage` (omitted when nil).
extension ProcessExit: Codable {
    private enum CodingKeys: String, CodingKey {
        case termination, stopRequested, stopStage
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            termination: try container.decode(ProcessTermination.self, forKey: .termination),
            stopRequested: try container.decode(Bool.self, forKey: .stopRequested),
            stopStage: try container.decodeIfPresent(StopStage.self, forKey: .stopStage)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(termination, forKey: .termination)
        try container.encode(stopRequested, forKey: .stopRequested)
        try container.encodeIfPresent(stopStage, forKey: .stopStage)
    }
}
