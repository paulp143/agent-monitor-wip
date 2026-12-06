import Foundation

/// The project instructions of one session, composed by the App from `.sylvr` and approved by the user (S8, D16).
public struct SessionInstructions: Sendable, Hashable {
    /// The composed prompt text, written to the session's prompt file (`SystemPromptComposer.compose`).
    public let text: String
    /// The trust digest the user approved (`ProjectTrust.digest`). Stored in the metadata; resume compares against it.
    public let digest: String

    public init(text: String, digest: String) {
        self.text = text
        self.digest = digest
    }
}
