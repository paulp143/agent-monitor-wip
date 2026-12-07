import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ControlCommandLine", .timeLimit(.minutes(1)))
struct ControlCommandLineTests {
    private let sessionText = "3F0C0E4A-0000-4000-8000-000000000001"
    private let noStdin: @Sendable () -> Data = { Data() }

    private func parse(_ args: [String], debug: Bool = false, stdin: @escaping @Sendable () -> Data = { Data() },
                       workingDirectory: String = "/work") throws(ControlUsageError) -> ControlCommandLine.ParsedCommand {
        try ControlCommandLine.parse(args, workingDirectory: workingDirectory, allowDataRootFlag: debug, readStdin: stdin)
    }

    @Test("a relative project is resolved against the working directory")
    func relativeProjectResolved() throws {
        let parsed = try parse(["start", "app", "--name", "Refactor"], workingDirectory: "/Users/u/code")
        #expect(parsed.request == .start(ControlStart(project: "/Users/u/code/app", name: "Refactor")))
    }

    @Test("an absolute project is kept as given")
    func absoluteProjectKept() throws {
        let parsed = try parse(["start", "/Users/u/app", "--model", "sonnet"])
        #expect(parsed.request == .start(ControlStart(project: "/Users/u/app", model: .sonnet)))
    }

    @Test("send with a dash reads the text from stdin")
    func sendDashReadsStdin() throws {
        let parsed = try parse(["send", sessionText, "-"], stdin: { Data("from stdin".utf8) })
        let session = try #require(UUID(uuidString: sessionText))
        #expect(parsed.request == .send(ControlSend(session: SessionID(uuid: session), text: "from stdin")))
    }

    @Test("send after -- takes words that start with a dash as text")
    func sendAfterTerminator() throws {
        let parsed = try parse(["send", sessionText, "--", "run", "npm", "test", "--silent"])
        let session = try #require(UUID(uuidString: sessionText))
        #expect(parsed.request == .send(ControlSend(session: SessionID(uuid: session), text: "run npm test --silent")))
    }

    @Test("send joins the remaining words into one text")
    func sendJoinsWords() throws {
        let parsed = try parse(["send", sessionText, "run", "the", "tests"])
        let session = try #require(UUID(uuidString: sessionText))
        #expect(parsed.request == .send(ControlSend(session: SessionID(uuid: session), text: "run the tests")))
    }

    @Test("stdin that is not UTF-8 is a usage error")
    func invalidStdinIsUsageError() {
        #expect(throws: ControlUsageError.self) {
            _ = try parse(["send", sessionText, "-"], stdin: { Data([0xFF, 0xFE]) })
        }
    }

    @Test("--data-root is a usage error unless allowed")
    func dataRootNeedsDebug() {
        #expect(throws: ControlUsageError.self) {
            _ = try parse(["--data-root", "/tmp/x", "list"], debug: false)
        }
        #expect((try? parse(["--data-root", "/tmp/x", "list"], debug: true))?.dataRoot == "/tmp/x")
    }

    @Test("unknown flags are usage errors")
    func unknownFlagsRefused() {
        #expect(throws: ControlUsageError.self) { _ = try parse(["list", "--bogus"]) }
        #expect(throws: ControlUsageError.self) { _ = try parse(["read", sessionText, "--tail", "0"]) }
        #expect(throws: ControlUsageError.self) { _ = try parse(["start", "/a", "--model", "gpt"]) }
        #expect(throws: ControlUsageError.self) { _ = try parse(["frobnicate"]) }
    }

    @Test("read takes a tail and --all")
    func readOptions() throws {
        let parsed = try parse(["read", sessionText, "--tail", "7", "--all"])
        let session = try #require(UUID(uuidString: sessionText))
        #expect(parsed.request == .read(ControlRead(session: SessionID(uuid: session), tail: 7, includeAll: true)))
    }

    @Test("help prints usage with exit 0")
    func helpExitsZero() async {
        let output = await ControlCLI.run(arguments: [], defaultDataRoot: URL(filePath: "/nonexistent"),
                                          allowDataRootFlag: false, workingDirectory: "/", readStdin: noStdin)
        #expect(output.exitCode == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self).contains("Sylvr ctl"))
    }

    @Test("a usage error prints usage to stderr and one badRequest envelope to stdout, exit 2")
    func usageErrorExitsTwo() async throws {
        let output = await ControlCLI.run(arguments: ["list", "--bogus"], defaultDataRoot: URL(filePath: "/nonexistent"),
                                          allowDataRootFlag: false, workingDirectory: "/", readStdin: noStdin)
        #expect(output.exitCode == 2)
        #expect(String(decoding: output.stderr, as: UTF8.self).contains("Sylvr ctl"))
        #expect(try ControlCoding.errorCode(inResponse: output.stdout) == .badRequest)
    }

    // MARK: - End to end: real socket, real service, real store

    /// A running server over a store with a fake launcher. The caller removes the root.
    private func startServer() throws -> (root: URL, store: SessionStore, launcher: FakeLauncher, server: ControlServer) {
        let root = try ControlTestSupport.makeShortRoot()
        let directory = try SessionDirectory.open(root: root)
        let launcher = FakeLauncher()
        let store = SessionStore(
            directory: directory, launcher: launcher, redactor: CredentialRedactor(environment: [:]),
            now: { Date(timeIntervalSince1970: 1_796_379_330) },
            openLog: { url throws(StorageError) in try SessionLogWriter(url: url) },
            logLimit: SessionLogWriter.defaultLimit, deleteWaitTimeout: .seconds(10), rules: nil,
            autoAllowTimeout: .seconds(5)
        )
        let service = SessionControlService(
            store: store, dataRoot: root, instructions: { _ in nil }, isTrusted: { _, _ in false },
            home: "/Users/tester", ancestry: { [$0] }
        )
        let server = try ControlServer.start(directory: directory, handler: service)
        return (root, store, launcher, server)
    }

    @Test("ctl list prints one envelope")
    func endToEndList() async throws {
        let (root, store, _, server) = try startServer()
        defer { server.stop(); ControlTestSupport.remove(root) }
        let project = root.appending(path: "projects/app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        _ = try await store.create(project: Project(directory: project), name: "Listed")

        let output = await ControlCLI.run(arguments: ["list"], defaultDataRoot: root, allowDataRootFlag: false,
                                          workingDirectory: "/", readStdin: noStdin)

        #expect(output.exitCode == 0)
        #expect(output.stdout.filter { $0 == 0x0A }.count == 1)
        #expect(String(decoding: output.stdout, as: UTF8.self).contains("\"name\":\"Listed\""))
    }

    @Test("ctl send reaches the session and logs the control origin")
    func endToEndSend() async throws {
        let (root, store, launcher, server) = try startServer()
        defer { server.stop(); ControlTestSupport.remove(root) }
        let project = root.appending(path: "projects/app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let id = try await store.create(project: Project(directory: project), name: nil)

        let output = await ControlCLI.run(arguments: ["send", id.description, "hello from the cli"], defaultDataRoot: root,
                                          allowDataRootFlag: false, workingDirectory: "/", readStdin: noStdin)

        #expect(output.exitCode == 0)
        #expect(launcher.handles.last?.controls.last != nil)
        #expect(launcher.handles.last?.prompts == ["[Message via Sylvr ctl, not from the user]\nhello from the cli"])
    }

    @Test("ctl read prints the documented records")
    func endToEndRead() async throws {
        let (root, store, launcher, server) = try startServer()
        defer { server.stop(); ControlTestSupport.remove(root) }
        let project = root.appending(path: "projects/app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let id = try await store.create(project: Project(directory: project), name: nil)
        let fake = try #require(launcher.handles.first)
        fake.emit(.assistantText(AssistantText(text: "the answer")))
        try await Task.sleep(for: .milliseconds(300))

        let output = await ControlCLI.run(arguments: ["read", id.description, "--tail", "5"], defaultDataRoot: root,
                                          allowDataRootFlag: false, workingDirectory: "/", readStdin: noStdin)

        #expect(output.exitCode == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self).contains("\"text\":\"the answer\""))
    }

    @Test("ctl without a running server exits 3")
    func endToEndNoServer() async throws {
        let root = try ControlTestSupport.makeShortRoot()
        defer { ControlTestSupport.remove(root) }

        let output = await ControlCLI.run(arguments: ["list"], defaultDataRoot: root, allowDataRootFlag: false,
                                          workingDirectory: "/", readStdin: noStdin)

        #expect(output.exitCode == 3)
        #expect(try ControlCoding.errorCode(inResponse: output.stdout) == .appNotRunning)
    }
}
