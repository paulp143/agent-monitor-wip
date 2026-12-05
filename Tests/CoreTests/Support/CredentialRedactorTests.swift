import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("CredentialRedactor")
struct CredentialRedactorTests {
    @Test("URL userinfo is redacted")
    func urlUserinfo() {
        let redactor = CredentialRedactor(environment: [:])
        #expect(redactor.redact("connect http://alice:hunter2@host.example/x") == "connect http://<redacted>@host.example/x")
    }

    @Test("the proxy password is redacted, also percent-decoded")
    func proxySecrets() {
        let redactor = CredentialRedactor(environment: [
            "HTTPS_PROXY": "http://bob:p%40ss-word@proxy.example:3128",
        ])
        #expect(redactor.redact("password p@ss-word and p%40ss-word appear") == "password <redacted> and <redacted> appear")
    }

    @Test("proxy credentials given without a scheme are redacted")
    func proxySecretsWithoutScheme() {
        let redactor = CredentialRedactor(environment: ["HTTP_PROXY": "alice:pass-word@proxy.example:3128"])
        #expect(redactor.redact("password pass-word and alice appear") == "password <redacted> and <redacted> appear")
    }

    @Test("a schemeless proxy value is cut before its path, so the password before the host is redacted")
    func proxySecretsWithoutSchemeStopAtPath() {
        let redactor = CredentialRedactor(environment: ["HTTP_PROXY": "user:pass@host/path@x"])
        #expect(redactor.redact("secret pass end") == "secret <redacted> end")
    }

    @Test("NO_PROXY and no_proxy values are not treated as proxy credentials")
    func noProxyIsNotCredential() {
        let redactor = CredentialRedactor(environment: [
            "NO_PROXY": "example.com,user@host",
            "no_proxy": "internal.example,admin@intranet",
        ])
        #expect(redactor.redact("connect example.com,user@host and admin@intranet") == "connect example.com,user@host and admin@intranet")
    }

    @Test("clean text is unchanged")
    func cleanText() {
        let redactor = CredentialRedactor(environment: ["HTTPS_PROXY": "http://bob:p%40ss-word@proxy.example:3128"])
        #expect(redactor.redact("Nothing secret here.") == "Nothing secret here.")
    }

    @Test("only stderr, agentError and launchFailed change")
    func onlyDiagnosticEventsChange() {
        let redactor = CredentialRedactor(environment: [:])
        let secretURL = "http://alice:hunter2@host.example"

        #expect(redactor.redact(.stderr(StderrLine(text: secretURL, isTruncated: true)))
            == .stderr(StderrLine(text: "http://<redacted>@host.example", isTruncated: true)))
        #expect(redactor.redact(.agentError(AgentError(message: secretURL, code: "c")))
            == .agentError(AgentError(message: "http://<redacted>@host.example", code: "c")))
        #expect(redactor.redact(.launchFailed(LaunchFailure(message: secretURL)))
            == .launchFailed(LaunchFailure(message: "http://<redacted>@host.example")))

        let prompt = AgentEvent.userMessage(UserMessage(text: secretURL))
        #expect(redactor.redact(prompt) == prompt)
    }

    @Test("an unknown event whose type has a proxy URL with credentials is stored without them")
    func unknownTypeRedacted() {
        let redactor = CredentialRedactor(environment: ["HTTPS_PROXY": "http://bob:pass-word@proxy.example:3128"])
        let type = "new_event http://alice:hunter2@host.example/x via pass-word"
        let event = AgentEvent.unknown(UnknownEvent(agentKind: nil, type: type, raw: .object([:])))

        let redacted = redactor.redact(event)

        #expect(redacted == .unknown(UnknownEvent(
            agentKind: nil, type: "new_event http://<redacted>@host.example/x via <redacted>", raw: .object([:])
        )))
        #expect(!String(describing: redacted).contains("hunter2"))
        #expect(!String(describing: redacted).contains("pass-word"))
    }

    @Test("an unknown event whose raw JSON has a proxy URL with credentials is stored without them")
    func unknownPayloadRedacted() {
        let redactor = CredentialRedactor(environment: ["HTTPS_PROXY": "http://bob:pass-word@proxy.example:3128"])
        let raw: JSONValue = .object([
            "type": .string("new_event"),
            "detail": .object([
                "url": .string("http://alice:hunter2@host.example/x"),
                "list": .array([.string("via pass-word"), .integer(7), .null]),
            ]),
        ])
        let event = AgentEvent.unknown(UnknownEvent(agentKind: nil, type: "new_event", raw: raw))

        let redacted = redactor.redact(event)

        #expect(redacted == .unknown(UnknownEvent(agentKind: nil, type: "new_event", raw: .object([
            "type": .string("new_event"),
            "detail": .object([
                "url": .string("http://<redacted>@host.example/x"),
                "list": .array([.string("via <redacted>"), .integer(7), .null]),
            ]),
        ]))))
        #expect(!String(describing: redacted).contains("hunter2"))
        #expect(!String(describing: redacted).contains("pass-word"))
    }
}
