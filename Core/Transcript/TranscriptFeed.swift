import Foundation

/// The chat of one session as the UI sees it: a load from the log, plus the live records that follow it.
///
/// A load is asynchronous, so a live record can arrive while it runs. Records that arrive during a load are buffered
/// and applied after it, skipping every record the load already contains (`sequence <= loadedSequence`). A record
/// that arrives before any load was requested is not applied: the log holds it, and the load reads the log.
public struct TranscriptFeed: Sendable {
    /// The chat, nil until a load has finished.
    public private(set) var transcript: Transcript?
    /// The sequence of the last record folded into `transcript`.
    public private(set) var loadedSequence = 0
    private var isLoading = false
    private var buffered: [(sequence: Int, record: AgentEventRecord)] = []

    public init() {}

    /// Marks a load as started and returns `true`. Records received until `finishLoad` or `failLoad` are buffered.
    /// Returns `false` and does nothing if the transcript is loaded or a load is already running.
    @discardableResult
    public mutating func beginLoad() -> Bool {
        guard transcript == nil, !isLoading else { return false }
        isLoading = true
        return true
    }

    /// Ends a load with the records of the log, which hold every record up to `sequence`. The buffered records newer
    /// than `sequence` are applied after them.
    public mutating func finishLoad(_ records: [AgentEventRecord], sequence: Int) {
        var folded = Transcript()
        for record in records {
            folded.append(record)
        }
        transcript = folded
        loadedSequence = sequence
        isLoading = false
        let pending = buffered
        buffered = []
        for entry in pending {
            receive(entry.record, sequence: entry.sequence)
        }
    }

    /// Ends a load that failed. The transcript stays unloaded, so the next `beginLoad` tries again.
    public mutating func failLoad() {
        isLoading = false
        buffered = []
    }

    /// Folds one live record. Ignored if it is not newer than the loaded log. Dropped if no load has been requested.
    public mutating func receive(_ record: AgentEventRecord, sequence: Int) {
        if isLoading {
            buffered.append((sequence, record))
            return
        }
        guard transcript != nil, sequence > loadedSequence else { return }
        transcript?.append(record)
        loadedSequence = sequence
    }
}
