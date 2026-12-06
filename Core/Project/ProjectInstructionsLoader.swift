import Foundation

/// The instructions a new session of a project would use, with their trust digest (S8, D16).
public enum ProjectInstructionsLoader {
    /// The composed instructions of `project` with the digest over the text and the passing skills (S8, D16). `nil` if
    /// the project has neither instructions, nor included context files, nor a passing skill. Without a text the
    /// prompt is empty, but the digest still covers the skills, so a changed skill asks again.
    /// - Parameter userBlocklist: The user's confirmed blocklist (S7), or `nil` if none is confirmed. The draft's Read
    ///   paths always apply on top of it (`ProjectConfig.load`).
    public static func instructions(for project: Project, userBlocklist: Blocklist?) -> SessionInstructions? {
        let blocklist = userBlocklist ?? Blocklist(draftVersion: Blocklist.currentDraftVersion, entries: [])
        let config = ProjectConfig.load(project, blocklist: blocklist)
        let composed = SystemPromptComposer.compose(config)
        let skills = config.skills.compactMap { status -> ProjectTrustSkill? in
            guard case .ready(let skill) = status else { return nil }
            return ProjectTrustSkill(name: skill.name, skillFile: skill.skillFile)
        }
        guard composed != nil || !skills.isEmpty else { return nil }
        return SessionInstructions(text: composed ?? "", digest: ProjectTrust.digest(composed: composed, skills: skills))
    }
}
