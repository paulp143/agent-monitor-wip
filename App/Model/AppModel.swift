import AgentMonitorCore
import AppKit
import Foundation
import Observation
import os

/// Diagnostics of the control channel (D17). Never logs a path.
private let controlLog = Logger(subsystem: "local.sylvr.app", category: "control")

/// An error with a message for the user, in German.
struct UserFacingError: Error {
    let message: String
}

/// The state the UI shows, and the commands it sends to `SessionStore`. Folds the store's updates into view state.
///
/// Start order (S5): subscribe to `store.updates()` first, then `restore()`, so that no update is lost.
/// Transcripts load on selection into a `TranscriptFeed`, which buffers the records that arrive during the load and
/// applies only those newer than the loaded log.
@MainActor
@Observable
final class AppModel {
    private(set) var snapshots: [SessionID: SessionSnapshot] = [:]
    private(set) var groups: [ProjectGroup] = []
    /// The chat of each session that was selected, loaded from its log and kept current by the live records.
    private(set) var feeds: [SessionID: TranscriptFeed] = [:]
    /// The chat that is shown. Selecting a session acknowledges its turn end, error or crash (D12).
    var selection: SessionID? {
        didSet {
            guard selection != oldValue, let id = selection else { return }
            loadTranscript(id)
            if let snapshot = snapshots[id] {
                acknowledgeIfSeen(snapshot)
            }
        }
    }
    /// Sessions whose chat starts after the start of the log: where the next older window ends (#8).
    private(set) var olderCursors: [SessionID: OlderLogCursor] = [:]
    /// Sessions with an older window being read.
    private(set) var loadingOlder: Set<SessionID> = []
    /// The item the chat scrolls to after an older window was put in front.
    @ObservationIgnored private var olderAnchors: [SessionID: Int] = [:]
    /// Set by a notification click: the chat that should scroll to its first pending card (S6 item 4).
    private(set) var revealRequest: SessionID?
    /// Set when the data folder cannot be used (for example a second app instance, Q9).
    private(set) var storageError: String?
    /// A short message shown until the user dismisses it.
    var transientMessage: String?
    /// Session files the last start could not restore (`SessionStore.skippedOnRestore`), shown in the sidebar.
    private(set) var skippedOnRestore = 0
    /// The newest rate limit of any session, memory only (S8). nil until the first event of this run.
    private(set) var usage: UsageState?
    /// The settings file as last read (S1).
    private(set) var claudeSetting: AppSettingsFile.LoadResult = .missing
    /// The result of the last search for claude, shown in the settings (S1).
    private(set) var claudeLocation: ClaudeLocationState = .unknown
    /// The Debug launch argument --claude-path; it wins over the setting.
    let claudePathArgument: String?

    /// The auto rules and the blocklist state (S7). `blocklistState` and `rulesState` are copies for the views.
    private(set) var blocklistState: RuleFile.BlocklistState = .unconfirmed
    private(set) var rulesState: RuleFile.RulesState = .missing
    private(set) var rulesEnabled = true

    @ObservationIgnored private let store: SessionStore?
    /// Holds the lock of the data root for the life of the app (D6). The control socket is bound under it (D17).
    @ObservationIgnored private let directory: SessionDirectory?
    @ObservationIgnored private var controlServer: ControlServer?
    @ObservationIgnored private let rules: RuleBook?
    @ObservationIgnored private let dataRoot: URL
    @ObservationIgnored private let chatTailBytes: Int
    @ObservationIgnored private let locator: ExecutableLocator
    @ObservationIgnored private var started = false
    @ObservationIgnored private let notifier = Notifier()
    @ObservationIgnored private var trigger = NotificationTrigger()

    init(environment: AppEnvironment) {
        let base = ProcessInfo.processInfo.environment
        let ruleBook = RuleBook(root: environment.dataRoot)
        let locator = ExecutableLocator.standard()
        let dataRoot = environment.dataRoot
        let argument = environment.claudePath
        self.rules = ruleBook
        self.dataRoot = dataRoot
        self.chatTailBytes = environment.chatTailBytes
        self.locator = locator
        self.claudePathArgument = argument
        do {
            let directory = try SessionDirectory.open(root: dataRoot)
            self.directory = directory
            // The path is read at every launch, so a change in the settings applies to the next session (S1).
            let launcher = ClaudeLauncher(
                locator: locator,
                baseEnvironment: base,
                account: UserAccount.current(),
                configuredPathProvider: { AppSettingsFile.claudePath(root: dataRoot, launchArgument: argument) }
            )
            self.store = SessionStore(
                directory: directory, launcher: launcher, redactor: CredentialRedactor(environment: base),
                rules: ruleBook,
                instructionsSource: { project in
                    ProjectInstructionsLoader.instructions(for: project, userBlocklist: Self.confirmedBlocklist(ruleBook))
                }
            )
        } catch {
            self.directory = nil
            self.store = nil
            self.storageError = Self.storageMessage(for: error)
        }
    }

    /// Reads the setting and searches claude again, for the settings tab.
    func refreshClaudeLocation() {
        claudeSetting = AppSettingsFile.load(root: dataRoot)
        claudeLocation = .searching
        let path = AppSettingsFile.claudePath(root: dataRoot, launchArgument: claudePathArgument)
        let locator = self.locator
        Task {
            do throws(ExecutableLocatorError) {
                claudeLocation = .found(try await locator.locate("claude", configuredPath: path))
            } catch {
                claudeLocation = .failed(error)
            }
        }
    }

    /// Saves a path typed in the settings. Returns the German error text, or nil when it was saved.
    func setClaudePath(_ raw: String) -> String? {
        switch ExecutableLocator.validateConfiguredPath(raw) {
        case .failure(.empty):
            return resetClaudePath()
        case .failure(.notAbsolute):
            return "Der Pfad muss mit / beginnen."
        case .failure(.notExecutable):
            return "Unter diesem Pfad liegt keine ausführbare Datei."
        case .success(let path):
            do {
                try AppSettingsFile.save(AppSettings(claudePath: path), root: dataRoot)
            } catch {
                return "Die Einstellung konnte nicht gespeichert werden."
            }
            refreshClaudeLocation()
            return nil
        }
    }

    /// Back to the automatic search. Returns the German error text, or nil.
    func resetClaudePath() -> String? {
        do {
            try AppSettingsFile.save(AppSettings(), root: dataRoot)
        } catch {
            return "Die Einstellung konnte nicht gespeichert werden."
        }
        refreshClaudeLocation()
        return nil
    }

    /// Subscribes to the updates, then restores the sessions of earlier runs. No process starts.
    func start() async {
        guard !started, let store else { return }
        started = true
        let updates = store.updates()
        Task {
            for await update in updates {
                apply(update)
            }
        }
        // Clears the markers of the visible chat when the app becomes active again.
        Task {
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                acknowledgeVisible()
            }
        }
        await notifier.refreshAuthorization()
        refreshRuleState()
        do {
            for snapshot in try await store.restore() {
                snapshots[snapshot.id] = snapshot
            }
            rebuildGroups()
            skippedOnRestore = await store.skippedOnRestore
        } catch {
            transientMessage = Self.message(for: error)
        }
        // After the restore, so a control call never sees a stopped session that is about to be restored (D17).
        startControl()
    }

    /// Stops every running session and returns once they are stopped, or after 10 seconds (D5).
    func quit() async {
        controlServer?.stop()
        await store?.stopAll(timeout: .seconds(10))
    }

    // MARK: - Commands

    /// Creates a session in `folder`. Refuses protected folders (Q6). On success the new chat is selected.
    /// The confirmed user blocklist (S7), or nil if none is confirmed. Project contexts are checked against it.
    nonisolated static func confirmedBlocklist(_ rules: RuleBook) -> Blocklist? {
        if case .confirmed(let blocklist) = rules.blocklistState { return blocklist }
        return nil
    }

    /// The project's instructions as a new session would use them, or nil (S8).
    func instructions(for project: Project) -> SessionInstructions? {
        ProjectInstructionsLoader.instructions(for: project, userBlocklist: rules.flatMap(Self.confirmedBlocklist))
    }

    /// The project's `.sylvr` content with the status of each file (S8).
    func projectConfig(for project: Project) -> ProjectConfig {
        let blocklist = rules.flatMap(Self.confirmedBlocklist) ?? Blocklist(draftVersion: Blocklist.currentDraftVersion, entries: [])
        return ProjectConfig.load(project, blocklist: blocklist)
    }

    /// Writes `.sylvr/instructions.md`. Errors are German texts (S8).
    func saveInstructions(_ text: String, for project: Project) throws(UserFacingError) {
        do {
            try ProjectConfigWriter.writeInstructions(text, in: project)
        } catch {
            throw UserFacingError(message: ProjectText.writeError(error))
        }
    }

    /// Writes `.sylvr/context.json` with the given relative paths, in order (S8).
    func saveContextFiles(_ paths: [String], for project: Project) throws(UserFacingError) {
        do {
            try ProjectConfigWriter.writeContextFiles(paths, in: project)
        } catch {
            throw UserFacingError(message: ProjectText.writeError(error))
        }
    }

    /// True if the user approved exactly these instructions for the project (S8, trust gate). An unreadable trust file
    /// counts as not approved, so the user is asked.
    func isTrusted(_ instructions: SessionInstructions, for project: Project) -> Bool {
        Self.isTrusted(instructions, for: project, root: dataRoot)
    }

    /// Whether the user approved these instructions for the project (S8). Read-only (R2).
    nonisolated static func isTrusted(_ instructions: SessionInstructions, for project: Project, root: URL) -> Bool {
        guard let trust = try? ProjectTrustFile.load(root: root) else { return false }
        return trust.isTrusted(instructions.digest, for: project)
    }

    /// The project's instructions as a session started through the control channel would get them (D17).
    nonisolated static func projectInstructions(_ project: Project, rules: RuleBook?) -> SessionInstructions? {
        ProjectInstructionsLoader.instructions(for: project, userBlocklist: rules.flatMap { confirmedBlocklist($0) })
    }

    /// Starts the control channel (D17) on the locked data root. A failure leaves the app usable and says so.
    private func startControl() {
        guard let directory, let store else { return }
        let root = dataRoot
        let rules = rules
        let service = SessionControlService(
            store: store, dataRoot: root,
            instructions: { project in Self.projectInstructions(project, rules: rules) },
            isTrusted: { project, instructions in Self.isTrusted(instructions, for: project, root: root) },
            home: NSHomeDirectory()
        )
        do {
            controlServer = try ControlServer.start(directory: directory, handler: service)
        } catch {
            controlLog.error("The control channel did not start: \(String(describing: error), privacy: .public)")
            transientMessage = "Die Agenten-Steuerung ist nicht verfügbar."
        }
    }

    /// Records the approval of these instructions for the project (S8).
    func approve(_ instructions: SessionInstructions, for project: Project) throws(UserFacingError) {
        do {
            var trust = try ProjectTrustFile.load(root: dataRoot)
            trust.approve(instructions.digest, for: project)
            try ProjectTrustFile.save(trust, root: dataRoot)
        } catch {
            throw UserFacingError(message: "Die Freigabe konnte nicht gespeichert werden.")
        }
    }

    func createSession(in folder: URL, name: String?, model: ClaudeModel? = nil,
                       instructions: SessionInstructions? = nil) async throws {
        let project = Project(directory: folder)
        guard !ProtectedLocations.isProtected(project.path, home: NSHomeDirectory()) else {
            throw UserFacingError(message: "Dieser Ordner ist geschützt. Bitte einen Ordner außerhalb von Schreibtisch, Dokumente und Downloads wählen.")
        }
        guard let store else {
            throw UserFacingError(message: storageError ?? "Der Datenordner ist nicht verfügbar.")
        }
        await notifier.requestAuthorizationIfNeeded()
        do {
            selection = try await store.create(project: project, name: name, model: model, instructions: instructions)
        } catch {
            throw UserFacingError(message: Self.message(for: error))
        }
    }

    /// Sends a message. A `/name` that names an available skill is expanded here, and the expanded prompt is sent
    /// with its label (S8). Anything else is sent unchanged.
    func send(_ prompt: String, to id: SessionID) {
        let skills = snapshots[id].map { availableSkills(for: $0.metadata.project) } ?? []
        if let expanded = SkillExpander.expand(prompt, skills: skills) {
            perform { store in try await store.send(expanded.prompt, skill: expanded.use, to: id) }
        } else {
            perform { store in try await store.send(prompt, to: id) }
        }
    }

    /// The names of the skills of a project, for the trust preview (all passing skills, trusted or not).
    func availableSkillNames(for project: Project) -> [String] {
        projectConfig(for: project).skills.compactMap { status in
            if case .ready(let skill) = status { return skill.name }
            return nil
        }
    }

    /// The passing skills of a project, but only while its current digest is trusted (S8, trust gate). A changed skill
    /// is not offered until the user has approved it again.
    func availableSkills(for project: Project) -> [Skill] {
        guard let instructions = instructions(for: project), isTrusted(instructions, for: project) else { return [] }
        return projectConfig(for: project).skills.compactMap { status in
            if case .ready(let skill) = status { return skill }
            return nil
        }
    }

    /// Switches the model of a session (S8). Refusals and failures are shown by the store's notices.
    func switchModel(_ id: SessionID, to choice: ClaudeModel) {
        perform { store in try await store.switchModel(id, to: choice) }
    }

    func respond(_ decision: UserDecision, requestId: String, in id: SessionID) {
        perform { store in try await store.respond(to: requestId, in: id, with: decision) }
    }

    /// Saves an allow rule (S7). Nothing is allowed by this call; the card answers the request afterwards.
    func saveRule(toolName: String, pattern: String?, scope: RuleScope) throws(UserFacingError) {
        guard let rules else { throw UserFacingError(message: "Die Regeln sind nicht verfügbar.") }
        let rule = AutoRule(id: UUID().uuidString.lowercased(), toolName: toolName, pattern: pattern,
                            scope: scope, createdAt: Date())
        do {
            try rules.add(rule)
        } catch {
            refreshRuleState()
            throw UserFacingError(message: "Die Regel konnte nicht gespeichert werden.")
        }
        refreshRuleState()
    }

    /// Deletes a rule. Matching requests ask again.
    func deleteRule(_ id: String) {
        guard let rules else { return }
        do {
            try rules.delete(ruleId: id)
        } catch {
            transientMessage = "Die Regel konnte nicht gelöscht werden."
        }
        refreshRuleState()
    }

    /// Confirms the blocklist draft (S7, D7). Rules apply afterwards.
    func confirmBlocklist() throws(UserFacingError) {
        guard let rules else { throw UserFacingError(message: "Die Sperrliste ist nicht verfügbar.") }
        do {
            try rules.confirmBlocklist()
        } catch {
            refreshRuleState()
            throw UserFacingError(message: "Die Sperrliste konnte nicht bestätigt werden.")
        }
        refreshRuleState()
    }

    /// Turns the rules on or off (OPEN-3, Settings).
    func setRulesEnabled(_ enabled: Bool) {
        guard let rules else { return }
        do {
            try rules.setEnabled(enabled)
        } catch {
            transientMessage = "Der Schalter konnte nicht gespeichert werden."
        }
        refreshRuleState()
    }

    /// The rules in force, for the table in Settings. Empty if the file is missing or unreadable.
    var autoRules: [AutoRule] {
        if case .loaded(let loaded) = rulesState {
            return loaded
        }
        return []
    }

    /// Copies the rule book's state into the observable properties.
    func refreshRuleState() {
        blocklistState = rules?.blocklistState ?? .unconfirmed
        rulesState = rules?.rulesState ?? .missing
        rulesEnabled = rules?.isEnabled ?? true
    }

    func interrupt(_ id: SessionID) {
        perform { store in try await store.interrupt(id) }
    }

    func stop(_ id: SessionID) {
        perform { store in await store.stop(id) }
    }

    func resume(_ id: SessionID) {
        perform { store in try await store.resume(id) }
    }

    func rename(_ id: SessionID, to name: String) {
        perform { store in try await store.rename(id, to: name) }
    }

    /// Selects a session from a notification click and asks its chat to show the first pending card.
    /// Answers nothing: the user still presses a button on the card (S5 rule, D3).
    func reveal(_ id: SessionID) {
        selection = id
        revealRequest = id
    }

    /// Called by the chat once it has scrolled to the pending card.
    func finishReveal() {
        revealRequest = nil
    }

    /// Deletes a stopped session and its files. A refusal or a failed removal shows a short message (S6 item 1).
    func delete(_ id: SessionID) {
        guard let store else { return }
        Task {
            do {
                try await store.delete(id)
            } catch {
                transientMessage = "Die Session konnte nicht gelöscht werden."
            }
        }
    }

    // MARK: - Updates

    private func apply(_ update: SessionUpdate) {
        switch update {
        case .snapshot(let snapshot):
            let previous = snapshots[snapshot.id]?.status
            snapshots[snapshot.id] = snapshot
            rebuildGroups()
            let visible = isVisible(snapshot.id)
            if let reason = trigger.evaluate(snapshot.id, from: previous, to: snapshot.status, isVisible: visible) {
                notifier.post(sessionName: snapshot.metadata.name, reason: reason, id: snapshot.id)
            }
            acknowledgeIfSeen(snapshot)
            notifier.updateBadge(count: snapshots.values.filter { $0.status.needsYouReason != nil }.count)
        case .record(let id, let sequence, let record):
            feeds[id]?.receive(record, sequence: sequence)
        case .usage(let state):
            usage = state
        case .removed(let id):
            snapshots[id] = nil
            feeds[id] = nil
            olderCursors[id] = nil
            loadingOlder.remove(id)
            olderAnchors[id] = nil
            if revealRequest == id {
                revealRequest = nil
            }
            trigger.forget(id)
            if selection == id {
                selection = nil
            }
            rebuildGroups()
            notifier.updateBadge(count: snapshots.values.filter { $0.status.needsYouReason != nil }.count)
            Task { await notifier.removeDelivered(for: id) }
        }
    }

    /// Loads the log of a chat once. The feed buffers the live records that arrive during the load.
    private func loadTranscript(_ id: SessionID) {
        guard let store else { return }
        guard feeds[id, default: TranscriptFeed()].beginLoad() else { return }
        Task {
            do {
                let loaded = try await store.transcript(id, tailBytes: chatTailBytes)
                let cursor = OlderLogCursor(tail: loaded.contents)
                olderCursors[id] = cursor
                feeds[id]?.finishLoad(loaded.contents.records, sequence: loaded.sequence, keepRecords: cursor != nil)
            } catch {
                feeds[id]?.failLoad()
                transientMessage = Self.message(for: error)
            }
        }
    }

    /// Reads the next older window of the log and puts it in front of the chat (#8).
    func loadOlder(_ id: SessionID) {
        guard let store, let cursor = olderCursors[id], cursor.canLoadMore, !loadingOlder.contains(id) else { return }
        loadingOlder.insert(id)
        Task {
            defer { loadingOlder.remove(id) }
            do {
                let window = try await store.olderTranscript(id, before: cursor.offset, maxBytes: chatTailBytes)
                guard let before = feeds[id]?.transcript?.items.count else { return }
                let anchor = feeds[id]?.prependOlder(window.records)
                // The anchor is stored only if this load changes the item count, so the next live message does not
                // scroll to a stale anchor.
                if let anchor, let after = feeds[id]?.transcript?.items.count, after > before {
                    olderAnchors[id] = anchor
                }
                olderCursors[id] = cursor.advanced(by: window)
            } catch {
                transientMessage = Self.message(for: error)
            }
        }
    }

    /// The item to scroll to after `loadOlder`, once.
    func takeOlderAnchor(_ id: SessionID) -> Int? {
        olderAnchors.removeValue(forKey: id)
    }

    /// Clears turn end, error and crash for a chat the user is looking at. Never answers a request (D12).
    private func acknowledgeIfSeen(_ snapshot: SessionSnapshot) {
        guard shouldAutoAcknowledge(status: snapshot.status, isVisible: isVisible(snapshot.id)) else { return }
        perform { store in await store.acknowledge(snapshot.id) }
    }

    private func acknowledgeVisible() {
        guard let id = selection, let snapshot = snapshots[id] else { return }
        acknowledgeIfSeen(snapshot)
    }

    /// True when the app is frontmost and this chat is selected.
    func isVisible(_ id: SessionID) -> Bool {
        NSApp.isActive && selection == id
    }

    private func rebuildGroups() {
        groups = ProjectGroup.group(Array(snapshots.values))
    }

    /// Runs a store command. A failure becomes the transient message.
    private func perform(_ operation: @escaping @Sendable (SessionStore) async throws -> Void) {
        guard let store else { return }
        Task {
            do {
                try await operation(store)
            } catch {
                transientMessage = Self.message(for: error)
            }
        }
    }

    // MARK: - Messages

    static func message(for error: any Error) -> String {
        guard let storeError = error as? SessionStoreError else {
            if let userError = error as? UserFacingError {
                return userError.message
            }
            return "Unbekannter Fehler: \(error)"
        }
        switch storeError {
        case .unknownSession: return "Die Session wurde nicht gefunden."
        case .notResumable: return "Diese Session kann nicht fortgesetzt werden."
        case .busy: return "Die Session arbeitet gerade oder wartet auf eine Antwort."
        case .notRunning: return "Die Session läuft nicht."
        case .agent: return "Claude hat den Befehl nicht angenommen. Die Anfrage ist eventuell nicht mehr offen."
        case .storage(let storage): return "Speicherfehler: \(storage)"
        }
    }

    private static func storageMessage(for error: any Error) -> String {
        if let storage = error as? StorageError, storage == .alreadyInUse {
            return "Eine andere Instanz von Sylvr nutzt diesen Datenordner bereits."
        }
        return "Der Datenordner konnte nicht geöffnet werden: \(error)"
    }
}
