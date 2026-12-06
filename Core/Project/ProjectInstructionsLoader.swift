import Foundation

/// The instructions a new session of a project would use, with their trust digest (S8, D16).
public enum ProjectInstructionsLoader {
    /// The composed instructions of `project`, or `nil` if it has no instructions and no included context files.
    /// - Parameter userBlocklist: The user's confirmed blocklist (S7), or `nil` if none is confirmed. The draft's Read
    ///   paths always apply on top of it (`ProjectConfig.load`).
    public static func instructions(for project: Project, userBlocklist: Blocklist?) -> SessionInstructions? {
        let blocklist = userBlocklist ?? Blocklist(draftVersion: Blocklist.currentDraftVersion, entries: [])
        let config = ProjectConfig.load(project, blocklist: blocklist)
        guard let text = SystemPromptComposer.compose(config) else { return nil }
        return SessionInstructions(text: text, digest: ProjectTrust.digest(composed: text, skills: []))
    }
}
