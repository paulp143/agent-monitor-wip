import Darwin
import Foundation
import Synchronization

/// Appends records to one session log (D6). The file is opened with `O_APPEND|O_NOFOLLOW|O_CLOEXEC`, mode 0600.
///
/// Each record is one `write(2)` of its line and a newline. A short write throws `.shortWrite`, and the writer then
/// refuses further appends: the torn line is skipped by the reader. Records are never rewritten.
public final class SessionLogWriter: Sendable {
    /// Writes `bytes` to `descriptor` and returns the number of bytes written, or `-errno` on failure.
    typealias RawWrite = @Sendable (_ descriptor: Int32, _ bytes: Data) -> Int

    /// The size limit of one log file (Q2, S6): 100 MiB. Past it, nothing more is written.
    public static let defaultLimit = 100 * 1024 * 1024
    /// Room above `limit` that `appendLimitMarker` may use, once, so that the log records where it stops (S6).
    static let markerReserve = 4096

    private struct State {
        /// Set after a failed or short write. Every later append is refused.
        var broken = false
        var closed = false
        /// Bytes in the file: the size at open plus every successful write.
        var size: Int
        var markerWritten = false
        /// Set on the first record refused for the limit. Every later record except the marker is refused too, so
        /// a small record cannot land after a refused large one and the marker stays the last record.
        var full = false
    }

    private let descriptor: Int32
    private let rawWrite: RawWrite
    private let limit: Int
    private let state: Mutex<State>

    /// Opens or creates the log. Refuses a symlink, a non-regular file and a foreign owner.
    public convenience init(url: URL) throws(StorageError) {
        try self.init(url: url, limit: Self.defaultLimit, rawWrite: Self.systemWrite)
    }

    /// Internal seam for tests: `rawWrite` replaces `write(2)`.
    convenience init(url: URL, rawWrite: @escaping RawWrite) throws(StorageError) {
        try self.init(url: url, limit: Self.defaultLimit, rawWrite: rawWrite)
    }

    /// Internal seam for tests: `limit` replaces `defaultLimit`.
    init(url: URL, limit: Int, rawWrite: @escaping RawWrite) throws(StorageError) {
        let path = url.path(percentEncoded: false)
        let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            let code = errno
            if code == ELOOP {
                throw .symlinkRefused(path: path)
            }
            throw .systemCallFailed(call: "open", errno: code)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw .systemCallFailed(call: "fstat", errno: code)
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(descriptor)
            throw .invalidFileName(url.lastPathComponent)
        }
        guard info.st_uid == geteuid() else {
            Darwin.close(descriptor)
            throw .foreignOwner(path: path)
        }
        if info.st_mode & 0o777 != 0o600, fchmod(descriptor, 0o600) != 0 {
            let code = errno
            Darwin.close(descriptor)
            throw .systemCallFailed(call: "fchmod", errno: code)
        }
        self.descriptor = descriptor
        self.rawWrite = rawWrite
        self.limit = limit
        // A log that ends with the limit marker is full, however small it is: the marker was written before a restart.
        let endsAtMarker = SessionLogReader.lastRecordIsLimitMarker(at: url)
        let size = Int(info.st_size)
        self.state = Mutex(State(
            size: size, markerWritten: endsAtMarker, full: endsAtMarker || size >= limit
        ))
    }

    deinit {
        close()
    }

    /// Appends one record as one line. Exactly one `write(2)` call per record. Nothing is written if the line would
    /// make the file larger than the limit.
    /// - Throws: `.encodingFailed`, `.shortWrite`, `.systemCallFailed` (also when the writer is closed or broken),
    ///   `.logLimitReached` when the limit would be exceeded.
    public func append(_ record: AgentEventRecord) throws(StorageError) {
        try write(record, reserve: 0)
    }

    /// Appends the record that says where the log stops. Like `append`, but the limit is raised by `markerReserve`,
    /// and this works only once per writer.
    /// - Throws: the errors of `append`.
    public func appendLimitMarker(_ record: AgentEventRecord) throws(StorageError) {
        try write(record, reserve: Self.markerReserve, marker: true)
    }

    private func write(_ record: AgentEventRecord, reserve: Int, marker: Bool = false) throws(StorageError) {
        let line: Data
        do {
            line = try EventLogCoding.encodeLine(record) + Data([0x0A])
        } catch {
            throw .encodingFailed
        }
        let outcome = state.withLock { state -> WriteOutcome in
            guard !state.closed else { return .closed }
            guard !state.broken else { return .broken }
            if marker {
                guard !state.markerWritten else { return .limitReached }
                state.markerWritten = true
            } else {
                guard !state.full else { return .limitReached }
            }
            guard state.size + line.count <= limit + reserve else {
                state.full = true
                return .limitReached
            }
            let written = rawWrite(descriptor, line)
            if written == line.count {
                state.size += written
            } else {
                state.broken = true
            }
            return .written(written)
        }
        switch outcome {
        case .closed:
            throw .systemCallFailed(call: "write", errno: EBADF)
        case .broken:
            throw .systemCallFailed(call: "write", errno: EIO)
        case .limitReached:
            throw .logLimitReached(limit: limit)
        case .written(let written) where written < 0:
            throw .systemCallFailed(call: "write", errno: Int32(-written))
        case .written(let written) where written != line.count:
            throw .shortWrite(expected: line.count, written: written)
        case .written:
            return
        }
    }

    private enum WriteOutcome {
        case closed, broken, limitReached, written(Int)
    }

    /// Closes the file. Later appends throw. Calling it twice does nothing.
    public func close() {
        let shouldClose = state.withLock { state -> Bool in
            guard !state.closed else { return false }
            state.closed = true
            return true
        }
        if shouldClose {
            Darwin.close(descriptor)
        }
    }

    static func systemWrite(_ descriptor: Int32, _ bytes: Data) -> Int {
        bytes.withUnsafeBytes { buffer -> Int in
            let count = Darwin.write(descriptor, buffer.baseAddress, buffer.count)
            return count >= 0 ? count : -Int(errno)
        }
    }
}

/// The records of a session log and the number of lines that could not be decoded.
public struct SessionLogContents: Sendable, Hashable {
    public var records: [AgentEventRecord]
    /// Undecodable lines and a torn last line (no newline). Empty lines are not counted.
    public var skippedLines: Int
    /// True when only the end of the log was read (`maxBytes`). The cut line is dropped and not counted as skipped.
    public var truncatedHead: Bool
    /// Offset of the first complete line read; 0 when the whole log was read (#8).
    public var headOffset: Int

    public init(records: [AgentEventRecord], skippedLines: Int, truncatedHead: Bool = false, headOffset: Int = 0) {
        self.records = records
        self.skippedLines = skippedLines
        self.truncatedHead = truncatedHead
        self.headOffset = headOffset
    }
}

public enum SessionLogReader {
    /// The most bytes the chat loads from the end of a log (Q3, S6): 16 MiB.
    public static let tailBytes = 16 * 1024 * 1024

    /// Reads the log, or only its last `maxBytes`. Opened with `O_RDONLY|O_NOFOLLOW`. Undecodable or partial lines
    /// are counted, never fatal. When the head is cut off, the line at the cut is dropped without being counted.
    /// Bytes read from the end of a log to find its last record. A limit marker is far smaller.
    static let tailProbeBytes = 4096

    /// True if the last complete record of the log is the limit marker (`host.logLimitReached`). Reads at most the last
    /// 4 KiB. A missing, unreadable or symlinked log is not a marker.
    static func lastRecordIsLimitMarker(at url: URL) -> Bool {
        guard let contents = try? read(url: url, maxBytes: tailProbeBytes), let last = contents.records.last else {
            return false
        }
        switch last.event {
        case .hostNotice(let error), .agentError(let error):
            return error.code == HostNoticeCode.logLimitReached.rawValue
        default:
            return false
        }
    }

    public static func read(url: URL, maxBytes: Int = Int.max) throws(StorageError) -> SessionLogContents {
        let path = url.path(percentEncoded: false)
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ELOOP {
                throw .symlinkRefused(path: path)
            }
            throw .systemCallFailed(call: "open", errno: code)
        }
        defer { Darwin.close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw .systemCallFailed(call: "fstat", errno: errno)
        }
        let size = Int(info.st_size)
        var data: Data
        var truncatedHead = false
        var headOffset = 0
        if size > maxBytes {
            // One byte before the cut tells whether the cut is at a line start.
            let start = size - maxBytes
            guard lseek(descriptor, off_t(start - 1), SEEK_SET) >= 0 else {
                throw .systemCallFailed(call: "lseek", errno: errno)
            }
            let tail = try readAll(descriptor)
            let atLineStart = tail.first == 0x0A
            let afterFirst = Data(tail.dropFirst())
            data = atLineStart ? afterFirst : dropFirstLine(afterFirst)
            headOffset = start + (afterFirst.count - data.count)
            truncatedHead = true
        } else {
            data = try readAll(descriptor)
        }

        let decoded = decodeLines(data)
        return SessionLogContents(
            records: decoded.records, skippedLines: decoded.skipped, truncatedHead: truncatedHead, headOffset: headOffset
        )
    }

    /// The complete lines in `[max(0, end - maxBytes), end)` (#8). `end` must be 0 or follow a newline. A line cut by
    /// the window start is dropped and the window starts after it. A single line longer than `maxBytes` is skipped
    /// whole and counted, so the cursor always moves.
    /// - Throws: `StorageError.invalidLogOffset` if `end` is past the file or not at a line start; open and read errors
    ///   as in `read`.
    public static func readWindow(url: URL, end: Int, maxBytes: Int = tailBytes) throws(StorageError) -> SessionLogWindow {
        let path = url.path(percentEncoded: false)
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ELOOP {
                throw .symlinkRefused(path: path)
            }
            throw .systemCallFailed(call: "open", errno: code)
        }
        defer { Darwin.close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw .systemCallFailed(call: "fstat", errno: errno)
        }
        let size = Int(info.st_size)
        guard end >= 0, end <= size else { throw .invalidLogOffset(end) }
        guard end > 0 else { return SessionLogWindow(records: [], skippedLines: 0, start: 0, end: 0) }
        guard try readRange(descriptor, from: end - 1, count: 1).first == 0x0A else {
            throw .invalidLogOffset(end)
        }

        let low = max(0, end - max(1, maxBytes))
        var start = low
        var data: Data
        if low == 0 {
            data = try readRange(descriptor, from: 0, count: end)
        } else {
            // The byte before `low` tells whether `low` is a line start.
            let chunk = try readRange(descriptor, from: low - 1, count: end - low + 1)
            if chunk.first == 0x0A {
                data = Data(chunk.dropFirst())
            } else {
                let body = chunk.dropFirst()
                let last = body.index(before: body.endIndex)
                // The only newline in the window ends the line that is too long: skip it, the cursor moves.
                guard let newline = body.firstIndex(of: 0x0A), newline < last else {
                    return SessionLogWindow(
                        records: [], skippedLines: 1, start: try lineStart(descriptor, before: low), end: end
                    )
                }
                let after = body.index(after: newline)
                start = low + (after - body.startIndex)
                data = Data(body[after...])
            }
        }
        let decoded = decodeLines(data)
        return SessionLogWindow(records: decoded.records, skippedLines: decoded.skipped, start: start, end: end)
    }

    /// Exactly `count` bytes at `offset` with pread(2); fewer only at the end of the file.
    private static func readRange(_ descriptor: Int32, from offset: Int, count: Int) throws(StorageError) -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        var done = 0
        while done < count {
            let read = data.withUnsafeMutableBytes { buffer in
                Darwin.pread(descriptor, buffer.baseAddress! + done, count - done, off_t(offset + done))
            }
            if read < 0 {
                if errno == EINTR { continue }
                throw .systemCallFailed(call: "pread", errno: errno)
            }
            if read == 0 { break }
            done += read
        }
        return Data(data.prefix(done))
    }

    /// The start of the line that contains the byte before `offset`: after the previous newline, or 0.
    private static func lineStart(_ descriptor: Int32, before offset: Int) throws(StorageError) -> Int {
        var upper = offset
        while upper > 0 {
            let lower = max(0, upper - 65_536)
            let chunk = try readRange(descriptor, from: lower, count: upper - lower)
            if let newline = chunk.lastIndex(of: 0x0A) {
                return lower + (newline - chunk.startIndex) + 1
            }
            upper = lower
        }
        return 0
    }

    /// Decodes the newline-terminated lines of `data`. Undecodable lines and a torn last line are counted as skipped.
    private static func decodeLines(_ data: Data) -> (records: [AgentEventRecord], skipped: Int) {
        var records: [AgentEventRecord] = []
        var skipped = 0
        var lineStart = data.startIndex
        for index in data.indices where data[index] == 0x0A {
            if let record = decodeOrSkip(data[lineStart..<index], skipped: &skipped) {
                records.append(record)
            }
            lineStart = data.index(after: index)
        }
        if lineStart < data.endIndex {
            // A line without its newline is torn: the writer writes the newline in the same write(2).
            skipped += 1
        }
        return (records, skipped)
    }

    /// The bytes after the first newline. Without a newline nothing is left: the whole chunk is one cut line.
    private static func dropFirstLine(_ data: Data) -> Data {
        guard let newline = data.firstIndex(of: 0x0A) else { return Data() }
        return Data(data[data.index(after: newline)...])
    }

    private static func decodeOrSkip(_ line: Data.SubSequence, skipped: inout Int) -> AgentEventRecord? {
        guard !line.isEmpty else { return nil }
        do {
            return try EventLogCoding.decodeLine(Data(line))
        } catch {
            skipped += 1
            return nil
        }
    }

    /// Reads a descriptor to its end. Shared with `MetadataFile`.
    static func readAll(_ descriptor: Int32) throws(StorageError) -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw .systemCallFailed(call: "read", errno: errno)
            }
            if count == 0 { return data }
            data.append(contentsOf: chunk[0..<count])
        }
    }
}
