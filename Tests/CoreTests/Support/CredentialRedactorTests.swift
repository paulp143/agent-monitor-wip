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
}
