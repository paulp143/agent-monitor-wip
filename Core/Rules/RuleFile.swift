import Darwin
import Foundation

/// The two rule files in the storage root (S7, `docs/spec/auto-rules.md`): `rules.json` with the allow rules, and
/// `blocklist.json` with the confirmation and the user's blocklist entries. Both are created 0600, written atomically,
/// and never read through a symlink (same rules as the metadata, `docs/spec/storage.md`).
public enum RuleFile {
    public static let formatVersion = 1
    public static let rulesFileName = "rules.json"
    public static let blocklistFileName = "blocklist.json"

    /// The rules on disk. `unreadable` means rules are off and the file is kept.
    public enum RulesState: Sendable, Hashable {
        case missing
        case loaded([AutoRule])
        case unreadable
    }

    /// The blocklist in force. Only `confirmed` lets rules apply: every other state makes every request ask. `missing`
    /// is a file that does not exist (a first start, or a deleted file); `unconfirmed` is a file without a confirmation,
    /// or with another draft version; `unreadable` is a damaged file (B6).
    public enum BlocklistState: Sendable, Hashable {
        case confirmed(Blocklist)
        case missing
        case unconfirmed
        case unreadable
    }

    /// `enabled` is optional, so a file without it keeps the rules on (OPEN-3: the switch "Automatische Regeln aktiv").
    private struct RulesDocument: Codable {
        let formatVersion: Int
        let enabled: Bool?
        let rules: [AutoRule]
    }

    /// `confirmedAt` is optional, so a file without it decodes and counts as unconfirmed.
    private struct BlocklistDocument: Codable {
        let formatVersion: Int
        let draftVersion: Int
        let confirmedAt: Date?
        let added: [BlocklistEntry]
    }

    // MARK: - Rules

    public static func loadRules(in root: URL) -> RulesState {
        switch readFile(root.appending(path: rulesFileName)) {
        case .missing:
            return .missing
        case .unreadable:
            return .unreadable
        case .bytes(let bytes):
            guard let document = try? PersistenceCoding.makeDecoder().decode(RulesDocument.self, from: bytes),
                  document.formatVersion == formatVersion else {
                return .unreadable
            }
            return .loaded(document.rules)
        }
    }

    /// Replaces the rules file with `rules`. Refused with `unreadableFile` if the file exists but cannot be read, so a
    /// corrupt file is never overwritten.
    public static func saveRules(_ rules: [AutoRule], enabled: Bool = true, in root: URL) throws(StorageError) {
        if case .unreadable = loadRules(in: root) {
            throw .unreadableFile(path: rulesFileName)
        }
        let bytes = try encode(RulesDocument(formatVersion: formatVersion, enabled: enabled, rules: rules))
        try writeAtomically(bytes, to: root.appending(path: rulesFileName).path(percentEncoded: false))
    }

    /// The rules switch. A missing or unreadable file counts as on: with no readable rules nothing applies anyway.
    public static func loadRulesEnabled(in root: URL) -> Bool {
        guard case .bytes(let bytes) = readFile(root.appending(path: rulesFileName)),
              let document = try? PersistenceCoding.makeDecoder().decode(RulesDocument.self, from: bytes) else {
            return true
        }
        return document.enabled ?? true
    }

    // MARK: - Blocklist

    public static func loadBlocklist(in root: URL) -> BlocklistState {
        switch readFile(root.appending(path: blocklistFileName)) {
        case .missing:
            return .missing
        case .unreadable:
            return .unreadable
        case .bytes(let bytes):
            guard let document = try? PersistenceCoding.makeDecoder().decode(BlocklistDocument.self, from: bytes),
                  document.formatVersion == formatVersion else {
                return .unreadable
            }
            guard document.confirmedAt != nil, document.draftVersion == Blocklist.currentDraftVersion else {
                return .unconfirmed
            }
            return .confirmed(Blocklist.draft.adding(document.added))
        }
    }

    /// Confirms the current draft at `date`. The user's entries of a readable file are kept; an unreadable file is
    /// replaced, because the user confirms the draft again in that case.
    public static func confirmBlocklist(in root: URL, at date: Date) throws(StorageError) {
        let added = addedBlocklistEntries(in: root)
        try writeBlocklist(BlocklistDocument(
            formatVersion: formatVersion, draftVersion: Blocklist.currentDraftVersion, confirmedAt: date, added: added
        ), in: root)
    }

    /// Appends an entry the user added. Refused with `unreadableFile` if the file exists but cannot be read.
    public static func addBlocklistEntry(_ entry: BlocklistEntry, in root: URL) throws(StorageError) {
        guard let current = readBlocklistDocument(in: root) else {
            if case .missing = readFile(root.appending(path: blocklistFileName)) {
                try writeBlocklist(BlocklistDocument(
                    formatVersion: formatVersion, draftVersion: Blocklist.currentDraftVersion, confirmedAt: nil, added: [entry]
                ), in: root)
                return
            }
            throw .unreadableFile(path: blocklistFileName)
        }
        try writeBlocklist(BlocklistDocument(
            formatVersion: formatVersion, draftVersion: current.draftVersion,
            confirmedAt: current.confirmedAt, added: current.added + [entry]
        ), in: root)
    }

    private static func addedBlocklistEntries(in root: URL) -> [BlocklistEntry] {
        readBlocklistDocument(in: root)?.added ?? []
    }

    private static func readBlocklistDocument(in root: URL) -> BlocklistDocument? {
        guard case .bytes(let bytes) = readFile(root.appending(path: blocklistFileName)),
              let document = try? PersistenceCoding.makeDecoder().decode(BlocklistDocument.self, from: bytes),
              document.formatVersion == formatVersion else {
            return nil
        }
        return document
    }

    private static func writeBlocklist(_ document: BlocklistDocument, in root: URL) throws(StorageError) {
        let bytes = try encode(document)
        try writeAtomically(bytes, to: root.appending(path: blocklistFileName).path(percentEncoded: false))
    }

    // MARK: - Files

    private enum FileRead {
        case missing
        case unreadable
        case bytes(Data)
    }

    /// Opens with `O_NOFOLLOW`; a symlink counts as unreadable.
    private static func readFile(_ url: URL) -> FileRead {
        let descriptor = Darwin.open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            return errno == ENOENT ? .missing : .unreadable
        }
        defer { Darwin.close(descriptor) }
        guard let bytes = try? SessionLogReader.readAll(descriptor) else {
            return .unreadable
        }
        return .bytes(bytes)
    }

    private static func encode<Value: Encodable>(_ value: Value) throws(StorageError) -> Data {
        do {
            return try PersistenceCoding.makeEncoder().encode(value)
        } catch {
            throw .encodingFailed
        }
    }

    /// Writes a unique temporary file next to `path` (mode 0600, synced), then renames it over `path`. The temporary
    /// file is removed on failure.
    private static func writeAtomically(_ bytes: Data, to path: String) throws(StorageError) {
        let temporary = path + ".\(UUID().uuidString.lowercased()).tmp"
        var renamed = false
        defer {
            if !renamed {
                unlink(temporary)
            }
        }
        try MetadataFile.writeNew(bytes, to: temporary)
        guard rename(temporary, path) == 0 else {
            throw .systemCallFailed(call: "rename", errno: errno)
        }
        renamed = true
    }
}
