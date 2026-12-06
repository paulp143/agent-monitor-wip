/// German text for the sidebar notice about session files that could not be restored at start.
enum RestoreNoticeText {
    /// The notice for `count` skipped session files, or nil when nothing was skipped.
    static func skipped(count: Int) -> String? {
        switch count {
        case ..<1:
            nil
        case 1:
            "1 Session konnte nicht geladen werden."
        default:
            "\(count) Sessions konnten nicht geladen werden."
        }
    }
}
