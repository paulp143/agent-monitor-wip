import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ControlProtocol", .timeLimit(.minutes(1)))
struct ControlProtocolTests {
    private let sessionText = "3F0C0E4A-0000-4000-8000-000000000001"

    private func decode(_ text: String) throws(ControlError) -> ControlRequest {
        try ControlCoding.decodeRequest(Data(text.utf8))
    }

    private func code(_ text: String) -> ControlErrorCode? {
        do {
            _ = try decode(text)
            return nil
        } catch {
            return error.code
        }
    }

    @Test("list, start, read and send decode")
    func commandsDecode() throws {
        #expect(try decode("{\"v\":1,\"command\":\"list\"}") == .list)
        #expect(try decode("{\"v\":1,\"command\":\"start\",\"project\":\"/a\",\"name\":\"R\",\"model\":\"sonnet\"}")
            == .start(ControlStart(project: "/a", name: "R", model: .sonnet)))
        let session = try #require(UUID(uuidString: sessionText))
        #expect(try decode("{\"v\":1,\"command\":\"read\",\"session\":\"\(sessionText)\",\"tail\":5,\"all\":true}")
            == .read(ControlRead(session: SessionID(uuid: session), tail: 5, includeAll: true)))
        #expect(try decode("{\"v\":1,\"command\":\"send\",\"session\":\"\(sessionText)\",\"text\":\"hi\"}")
            == .send(ControlSend(session: SessionID(uuid: session), text: "hi")))
    }

    @Test("read defaults to the default tail and no --all")
    func readDefaults() throws {
        let session = try #require(UUID(uuidString: sessionText))
        #expect(try decode("{\"v\":1,\"command\":\"read\",\"session\":\"\(sessionText)\"}")
            == .read(ControlRead(session: SessionID(uuid: session))))
    }

    @Test("a request with an extra key is refused", arguments: [
        "argv", "permissionMode", "settingSources", "appendSystemPrompt", "env", "resume", "instructions",
    ])
    func extraKeyRefused(key: String) {
        #expect(code("{\"v\":1,\"command\":\"list\",\"\(key)\":\"x\"}") == .badRequest)
    }

    @Test("removed commands are unknown commands", arguments: [
        "respond", "delete", "stop", "interrupt", "rename", "switchModel", "rules", "trust",
    ])
    func removedCommandsUnknown(command: String) {
        #expect(code("{\"v\":1,\"command\":\"\(command)\"}") == .unknownCommand)
    }

    @Test("version 2 is unsupportedVersion")
    func versionTwo() {
        #expect(code("{\"v\":2,\"command\":\"list\"}") == .unsupportedVersion)
    }

    @Test("a missing version is badRequest")
    func missingVersion() {
        #expect(code("{\"command\":\"list\"}") == .badRequest)
    }

    @Test("a non-UUID session is badRequest")
    func nonUUIDSession() {
        #expect(code("{\"v\":1,\"command\":\"send\",\"session\":\"nope\",\"text\":\"x\"}") == .badRequest)
    }

    @Test("an unknown model is invalidModel")
    func unknownModel() {
        #expect(code("{\"v\":1,\"command\":\"start\",\"project\":\"/a\",\"model\":\"gpt\"}") == .invalidModel)
    }

    @Test("a tail outside 1 to 1000 is badRequest", arguments: [0, 1001, -1])
    func tailOutOfRange(tail: Int) {
        #expect(code("{\"v\":1,\"command\":\"read\",\"session\":\"\(sessionText)\",\"tail\":\(tail)}") == .badRequest)
    }

    @Test("a request over 512 KiB is badRequest")
    func oversizedRequest() {
        let padding = String(repeating: "a", count: ControlProtocol.maxRequestBytes)
        #expect(code("{\"v\":1,\"command\":\"send\",\"session\":\"\(sessionText)\",\"text\":\"\(padding)\"}") == .badRequest)
    }

    @Test("invalid UTF-8 and a non-object are badRequest")
    func invalidBytes() {
        #expect(code("[1,2]") == .badRequest)
        var bytes = Data("{\"v\":1,\"command\":\"list\",\"x\":\"".utf8)
        bytes.append(0xFF)
        bytes.append(contentsOf: Data("\"}".utf8))
        do {
            _ = try ControlCoding.decodeRequest(bytes)
            Issue.record("invalid UTF-8 was accepted")
        } catch {
            #expect(error.code == .badRequest)
        }
    }

    @Test("every error code has its exit code")
    func exitCodes() {
        let expected: [ControlErrorCode: Int32] = [
            .storage: 1, .agent: 1, .internalError: 1, .timeout: 1, .protocolError: 1, .serverBusy: 1,
            .badRequest: 2, .unsupportedVersion: 2, .unknownCommand: 2, .invalidProject: 2, .invalidModel: 2,
            .invalidName: 2, .emptyText: 2, .textTooLong: 2,
            .appNotRunning: 3, .unknownSession: 4, .sessionBusy: 5, .notResumable: 5,
            .protectedProject: 6, .selfTarget: 6, .rateLimited: 6, .crossProject: 6,
        ]
        #expect(Set(expected.keys) == Set(ControlErrorCode.allCases))
        for code in ControlErrorCode.allCases {
            #expect(code.exitCode == expected[code])
        }
    }

    @Test("encodeRequest round-trips through decodeRequest")
    func roundTrip() throws {
        let session = try #require(UUID(uuidString: sessionText))
        let requests: [ControlRequest] = [
            .list,
            .start(ControlStart(project: "/a/b", name: nil, model: .haiku)),
            .read(ControlRead(session: SessionID(uuid: session), tail: 7, includeAll: false)),
            .send(ControlSend(session: SessionID(uuid: session), text: "line\nbreak")),
        ]
        for request in requests {
            let line = ControlCoding.encodeRequest(request)
            #expect(line.last == 0x0A)
            #expect(try ControlCoding.decodeRequest(line) == request)
        }
    }
}
