import Foundation

/// What the Settings tab shows for the blocklist (B6). A first start is not an error; a file that is gone or damaged
/// after the rules were used is.
public enum BlocklistStatus: Sendable, Hashable {
    case confirmed(Blocklist)
    /// Readable but not confirmed (or another draft version), or a first start without any rule file.
    case notConfirmed
    /// Unreadable, or missing while the rules exist.
    case missingOrDamaged

    public init(blocklist: RuleFile.BlocklistState, rules: RuleFile.RulesState) {
        switch (blocklist, rules) {
        case (.confirmed(let list), _): self = .confirmed(list)
        case (.unconfirmed, _): self = .notConfirmed
        case (.unreadable, _): self = .missingOrDamaged
        case (.missing, .missing): self = .notConfirmed
        case (.missing, _): self = .missingOrDamaged
        }
    }
}
