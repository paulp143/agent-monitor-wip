import Darwin
import Foundation
import Synchronization
import Testing
@testable import AgentMonitorCore

@Suite("SessionLog")
struct SessionLogTests {
    private func record(_ index: Int) -> AgentEventRecord {
        // Whole seconds, so the ISO 8601 round trip is exact (fractions of a Double are not).
        AgentEventRecord(
            timestamp: Date(timeIntervalSince1970: 1_796_379_330 + Double(index)),
            event: index.isMultiple(of: 2)
                ? .userMessage(UserMessage(text: "prompt \(index)"))
                : .agentError(AgentError(message: "error \(index)", code: "test.code"))
        )
    }

    /// Records every `write` call of a writer under test and answers with a fixed count.
    private final class WriteCalls: Sendable {
        let calls = Mutex<[Data]>([])
    }

    @Test("a new log has mode 0600")
    func newLogMode() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let url = folder.appending(path: "\(SessionID()).jsonl")

        let writer = try SessionLogWriter(url: url)
        writer.close()

        #expect(try StorageTestSupport.permissions(of: url.path(percentEncoded: false)) == 0o600)
    }

    @Test("a symlinked log path is refused")
    func symlinkedLogRefused() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let target = folder.appending(path: "target.jsonl")
        FileManager.default.createFile(atPath: target.path(percentEncoded: false), contents: Data())
        let url = folder.appending(path: "\(SessionID()).jsonl")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

        #expect(throws: StorageError.self) {
            _ = try SessionLogWriter(url: url)
        }
    }

    @Test("each append calls write once with one full line")
    func oneWritePerRecord() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let calls = WriteCalls()
        let writer = try SessionLogWriter(url: folder.appending(path: "\(SessionID()).jsonl")) { descriptor, bytes in
            calls.calls.withLock { $0.append(bytes) }
            return bytes.count
        }
        defer { writer.close() }

        try writer.append(record(0))
        try writer.append(record(1))

        let written = calls.calls.withLock { $0 }
        #expect(written.count == 2)
        for (index, bytes) in written.enumerated() {
            #expect(bytes == (try EventLogCoding.encodeLine(record(index))) + Data([0x0A]))
        }
    }

    @Test("a short write throws and blocks further appends")
    func shortWriteBlocks() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let calls = WriteCalls()
        let writer = try SessionLogWriter(url: folder.appending(path: "\(SessionID()).jsonl")) { _, bytes in
            calls.calls.withLock { $0.append(bytes) }
            return bytes.count - 3
        }
        defer { writer.close() }

        let expected = try EventLogCoding.encodeLine(record(0)).count + 1
        #expect(throws: StorageError.shortWrite(expected: expected, written: expected - 3)) {
            try writer.append(record(0))
        }
        #expect(throws: StorageError.self) {
            try writer.append(record(1))
        }
        #expect(calls.calls.withLock { $0.count } == 1)
    }

    @Test("N appends read back equal")
    func appendsReadBack() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let url = folder.appending(path: "\(SessionID()).jsonl")
        let writer = try SessionLogWriter(url: url)
        let records = (0..<20).map(record)
        for item in records {
            try writer.append(item)
        }
        writer.close()

        let contents = try SessionLogReader.read(url: url)

        #expect(contents.records == records)
        #expect(contents.skippedLines == 0)
    }

    @Test("torn and garbage lines are skipped and counted")
    func tornAndGarbageSkipped() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let url = folder.appending(path: "\(SessionID()).jsonl")
        let good = try EventLogCoding.encodeLine(record(0))
        var bytes = good + Data([0x0A])
        bytes += Data("this is not json\n".utf8)
        bytes += Data("{\"v\":1}\n".utf8)
        bytes += Data(try EventLogCoding.encodeLine(record(1)).prefix(10))
        try bytes.write(to: url)

        let contents = try SessionLogReader.read(url: url)

        #expect(contents.records == [record(0)])
        #expect(contents.skippedLines == 3)
    }

    /// The size of a file in bytes, read without following a symlink.
    private func fileSize(_ url: URL) throws -> Int {
        var info = stat()
        try #require(lstat(url.path(percentEncoded: false), &info) == 0)
        return Int(info.st_size)
    }

    @Test("append beyond the limit throws logLimitReached and writes nothing")
    func appendBeyondLimitWritesNothing() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let url = folder.appending(path: "\(SessionID()).jsonl")
        let writer = try SessionLogWriter(url: url, limit: 1024, rawWrite: SessionLogWriter.systemWrite)
        defer { writer.close() }

        var thrown: StorageError?
        for index in 0..<100 {
            do {
                try writer.append(record(index))
            } catch {
                thrown = error
                break
            }
        }
        #expect(thrown == .logLimitReached(limit: 1024))
        let sizeAtLimit = try fileSize(url)
        #expect(sizeAtLimit <= 1024)

        #expect(throws: StorageError.logLimitReached(limit: 1024)) {
            try writer.append(record(999))
        }
        #expect(try fileSize(url) == sizeAtLimit)
    }

    @Test("the limit counts an existing file's size at open")
    func limitCountsExistingSize() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let url = folder.appending(path: "\(SessionID()).jsonl")
        FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: Data(repeating: 0x20, count: 1000))
        let writer = try SessionLogWriter(url: url, limit: 1024, rawWrite: SessionLogWriter.systemWrite)
        defer { writer.close() }

        #expect(throws: StorageError.logLimitReached(limit: 1024)) {
            try writer.append(record(0))
        }
    }

    @Test("the limit marker uses the reserve once")
    func limitMarkerUsesReserveOnce() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let url = folder.appending(path: "\(SessionID()).jsonl")
        let writer = try SessionLogWriter(url: url, limit: 1024, rawWrite: SessionLogWriter.systemWrite)
        defer { writer.close() }
        for index in 0..<100 {
            do {
                try writer.append(record(index))
            } catch {
                break
            }
        }

        try writer.appendLimitMarker(record(500))
        #expect(throws: StorageError.logLimitReached(limit: 1024)) {
            try writer.appendLimitMarker(record(501))
        }
        #expect(throws: StorageError.logLimitReached(limit: 1024)) {
            try writer.append(record(502))
        }
        let contents = try SessionLogReader.read(url: url)
        #expect(contents.records.last == record(500))
    }

    /// A user message with the given text. Whole-second timestamp, so reads compare equal.
    private func message(_ text: String) -> AgentEventRecord {
        AgentEventRecord(
            timestamp: Date(timeIntervalSince1970: 1_796_379_330),
            event: .userMessage(UserMessage(text: text))
        )
    }

    @Test("after a refused record a smaller record is refused too, and the marker stays last")
    func refusalIsStickyForSmallerRecords() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let url = folder.appending(path: "\(SessionID()).jsonl")
        let writer = try SessionLogWriter(url: url, limit: 1024, rawWrite: SessionLogWriter.systemWrite)
        defer { writer.close() }
        try writer.append(message("first"))

        // Larger than the limit: refused, and this starts the limit state.
        #expect(throws: StorageError.logLimitReached(limit: 1024)) {
            try writer.append(message(String(repeating: "x", count: 2000)))
        }
        // Small enough to fit below the limit, but the writer has already refused a record: refused too.
        #expect(throws: StorageError.logLimitReached(limit: 1024)) {
            try writer.append(message("small"))
        }
        try writer.appendLimitMarker(record(500))

        let contents = try SessionLogReader.read(url: url)
        #expect(contents.records == [message("first"), record(500)])
        #expect(contents.skippedLines == 0)
    }

    @Test("mixed record sizes: the first refusal stops every later record, marker last")
    func mixedSizesStopAtFirstRefusal() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let url = folder.appending(path: "\(SessionID()).jsonl")
        let writer = try SessionLogWriter(url: url, limit: 2048, rawWrite: SessionLogWriter.systemWrite)
        defer { writer.close() }
        let sizes = [40, 400, 30, 900, 20, 1500, 10, 30, 5]
        let items = sizes.enumerated().map { message("\($0.offset)" + String(repeating: "m", count: $0.element)) }

        var written: [Bool] = []
        for item in items {
            do {
                try writer.append(item)
                written.append(true)
            } catch {
                #expect(error == .logLimitReached(limit: 2048))
                written.append(false)
            }
        }

        let firstRefusal = try #require(written.firstIndex(of: false))
        #expect(firstRefusal > 0)
        #expect(written.dropFirst(firstRefusal).allSatisfy { $0 == false })
        let sizeAtRefusal = try fileSize(url)
        try writer.appendLimitMarker(record(500))

        let contents = try SessionLogReader.read(url: url)
        #expect(contents.records == Array(items.prefix(firstRefusal)) + [record(500)])
        #expect(contents.skippedLines == 0)
        #expect(try fileSize(url) > sizeAtRefusal)
    }

    @Test("read with maxBytes drops the partial first line without counting it")
    func tailReadDropsPartialLine() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let url = folder.appending(path: "\(SessionID()).jsonl")
        let lines = try (0..<5).map { try EventLogCoding.encodeLine(record($0)) + Data([0x0A]) }
        FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: lines.reduce(Data(), +))
        let lastLength = lines[4].count

        let inside = try SessionLogReader.read(url: url, maxBytes: lastLength + 10)
        #expect(inside.records == [record(4)])
        #expect(inside.skippedLines == 0)
        #expect(inside.truncatedHead)

        let atBoundary = try SessionLogReader.read(url: url, maxBytes: lastLength)
        #expect(atBoundary.records == [record(4)])
        #expect(atBoundary.skippedLines == 0)
        #expect(atBoundary.truncatedHead)
    }

    @Test("truncatedHead is false for a small file")
    func smallFileIsNotTruncated() throws {
        let folder = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(folder) }
        let url = folder.appending(path: "\(SessionID()).jsonl")
        let writer = try SessionLogWriter(url: url)
        try writer.append(record(0))
        writer.close()

        #expect(try SessionLogReader.read(url: url).truncatedHead == false)
        #expect(try SessionLogReader.read(url: url, maxBytes: 1_000_000).truncatedHead == false)
    }
}
