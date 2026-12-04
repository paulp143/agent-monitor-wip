import Foundation

/// Removes credentials from text before it is logged or shown (see `docs/spec/storage.md`).
///
/// Two rules apply to every text: the userinfo of a URL (`scheme://user:pass@`) becomes `scheme://<redacted>@`,
/// and every literal secret becomes `<redacted>`. The literal secrets are the user and password of the userinfo
/// of every proxy variable in the environment, raw and percent-decoded. `NO_PROXY` and `no_proxy` hold host lists, not
/// proxy URLs, so they are read only for the scheme form. Values shorter than 4 characters are not collected,
/// because they would match ordinary text.
public struct CredentialRedactor: Sendable, Hashable {
    /// Literal secrets, longest first, so that a secret never hides a longer one.
    private let secrets: [String]

    /// The environment must be the base environment the child processes are started from, so that every proxy
    /// secret the child can see is known here.
    public init(environment: [String: String]) {
        var collected: Set<String> = []
        for (name, value) in environment where name.lowercased().hasSuffix("proxy") {
            let isNoProxy = name.lowercased() == "no_proxy"
            for part in Self.userinfoParts(of: value, allowsSchemeless: !isNoProxy) {
                for candidate in [part, part.removingPercentEncoding ?? part] where candidate.count >= 4 {
                    collected.insert(candidate)
                }
            }
        }
        self.secrets = collected.sorted { lhs, rhs in
            lhs.count != rhs.count ? lhs.count > rhs.count : lhs < rhs
        }
    }

    /// Replaces the userinfo of every URL and every literal secret.
    public func redact(_ text: String) -> String {
        var result = Self.redactURLUserinfo(text)
        for secret in secrets {
            result = result.replacingOccurrences(of: secret, with: "<redacted>")
        }
        return result
    }

    /// Redacts the text of `stderr`, `agentError` and `launchFailed`, the `type` of `unknown`, and every string in its
    /// raw JSON (keys unchanged). Every other event is returned unchanged.
    public func redact(_ event: AgentEvent) -> AgentEvent {
        switch event {
        case .stderr(let line):
            return .stderr(StderrLine(text: redact(line.text), isTruncated: line.isTruncated))
        case .agentError(let error):
            return .agentError(AgentError(message: redact(error.message), code: error.code))
        case .launchFailed(let failure):
            return .launchFailed(LaunchFailure(message: redact(failure.message)))
        case .unknown(let unknown):
            return .unknown(UnknownEvent(
                agentKind: unknown.agentKind, type: unknown.type.map { redact($0) }, raw: redactJSON(unknown.raw)
            ))
        default:
            return event
        }
    }

    // MARK: - Helpers

    /// Redacts every string leaf of a JSON tree. Numbers, booleans, null and object keys are unchanged.
    private func redactJSON(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let text):
            return .string(redact(text))
        case .array(let items):
            return .array(items.map { redactJSON($0) })
        case .object(let members):
            return .object(members.mapValues { redactJSON($0) })
        case .null, .bool, .integer, .double:
            return value
        }
    }

    /// The user and the password of the userinfo of `value`, if it has one. Without a scheme (`user:pass@host`,
    /// as some tools write a proxy) the userinfo is everything before the last `@`, if `allowsSchemeless` is set.
    private static func userinfoParts(of value: String, allowsSchemeless: Bool) -> [String] {
        let userinfo: Substring
        if let scheme = value.range(of: "://") {
            let authority = value[scheme.upperBound...].prefix { $0 != "/" }
            guard let at = authority.lastIndex(of: "@") else { return [] }
            userinfo = authority[..<at]
        } else {
            guard allowsSchemeless else { return [] }
            // The authority ends at the first `/`, as in the scheme form, so a path with an `@` is not collected.
            let authority = value.prefix { $0 != "/" }
            guard let at = authority.lastIndex(of: "@") else { return [] }
            userinfo = authority[..<at]
        }
        guard let colon = userinfo.firstIndex(of: ":") else { return [String(userinfo)] }
        return [String(userinfo[..<colon]), String(userinfo[userinfo.index(after: colon)...])]
    }

    /// `scheme://user:pass@host` becomes `scheme://<redacted>@host`. The authority ends at `/`, whitespace or a quote.
    private static func redactURLUserinfo(_ text: String) -> String {
        var result = ""
        var rest = text[...]
        while let scheme = rest.range(of: "://") {
            result += rest[..<scheme.upperBound]
            let afterScheme = rest[scheme.upperBound...]
            let end = afterScheme.firstIndex { $0 == "/" || $0.isWhitespace || $0 == "\"" || $0 == "'" }
                ?? afterScheme.endIndex
            let authority = afterScheme[..<end]
            if let at = authority.lastIndex(of: "@") {
                result += "<redacted>@"
                result += authority[authority.index(after: at)...]
            } else {
                result += authority
            }
            rest = afterScheme[end...]
        }
        result += rest
        return result
    }
}
