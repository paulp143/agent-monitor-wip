import Foundation

/// One blocklist entry (D7, S7 plan §4 and §6). Always asks, whatever a rule says.
/// - Bash (`toolName` `Bash`): `pattern` is a word pattern. Words are compared with their basename; `*` alone matches
///   any number of words, a trailing `*` in a word is a prefix. An entry matches at any word start.
/// - Other tools with a pattern (Read, Edit): `pattern` is a path glob (`RuleGlob`, path mode) matched at any depth.
///   A Read entry `**/<name>` also matches a Bash command with a word whose basename matches `<name>` (B1b).
/// - No pattern: every request of that tool.
/// `toolName` is an exact name, or a glob with `*` (`mcp__*`).
public struct BlocklistEntry: Sendable, Hashable, Codable {
    public let toolName: String
    public let pattern: String?

    public init(toolName: String, pattern: String? = nil) {
        self.toolName = toolName
        self.pattern = pattern
    }
}

/// The blocklist in force: the compiled draft plus the entries the user added (S7 plan §6). Pure value; the file that
/// keeps the confirmation and the added entries is `RuleFile`.
public struct Blocklist: Sendable, Hashable {
    /// Version of the compiled draft. A file confirmed for another version counts as unconfirmed.
    public static let currentDraftVersion = 3

    public let draftVersion: Int
    public let entries: [BlocklistEntry]

    public init(draftVersion: Int, entries: [BlocklistEntry]) {
        self.draftVersion = draftVersion
        self.entries = entries
    }

    /// The compiled draft. Matching does not depend on the user's file, so an emptied file cannot disable it.
    public static let draft = Blocklist(draftVersion: currentDraftVersion, entries: draftEntries)

    /// The draft plus the user's entries.
    public func adding(_ added: [BlocklistEntry]) -> Blocklist {
        Blocklist(draftVersion: draftVersion, entries: entries + added)
    }

    /// The first entry that matches the request, or nil. `relativePath` is the resolved path of a Read or Edit request
    /// relative to the project root (nil if it does not resolve); it is matched at any depth.
    public func match(_ request: PermissionRequest, relativePath: String?) -> BlocklistEntry? {
        let command = request.input["command"]?.stringValue
        return entries.first { entry in
            // B1b: a Read name entry (`**/.env*`, …) also applies to the words of a Bash command, inside the project too.
            if request.toolName == "Bash", entry.toolName == "Read", let pattern = entry.pattern,
               let name = Self.sensitiveName(pattern) {
                guard let command else { return false }
                return Self.commandNamesFile(name, command: command)
            }
            guard Self.toolNameMatches(entry.toolName, request.toolName) else { return false }
            guard let pattern = entry.pattern else { return true }
            if entry.toolName == "Bash" {
                guard let command else { return false }
                return Self.bashMatches(pattern, command: command)
            }
            guard let relativePath else { return false }
            return Self.pathMatches(pattern, relativePath: relativePath)
        }
    }

    // MARK: - Matching

    /// Exact name, or a glob with `*` in which `*` matches any run of characters.
    static func toolNameMatches(_ pattern: String, _ name: String) -> Bool {
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false)
        guard parts.count > 1 else { return pattern == name }
        var rest = Substring(name)
        guard let first = parts.first, rest.hasPrefix(first) else { return false }
        rest = rest.dropFirst(first.count)
        guard let last = parts.last, rest.count >= last.count, rest.hasSuffix(last) else { return false }
        rest = rest.dropLast(last.count)
        for middle in parts.dropFirst().dropLast() {
            guard let range = rest.range(of: middle) else { return false }
            rest = rest[range.upperBound...]
        }
        return true
    }

    /// `<name>` for a Read pattern `**/<name>` whose name has no `/` and is not only `*`; nil otherwise (B1b).
    static func sensitiveName(_ pattern: String) -> String? {
        guard pattern.hasPrefix("**/") else { return nil }
        let name = String(pattern.dropFirst(3))
        guard !name.isEmpty, !name.contains("/"), name.contains(where: { $0 != "*" }) else { return nil }
        return name
    }

    /// True if a path part of a word of `command` has a basename that matches `name` (path glob, case-insensitive).
    static func commandNamesFile(_ name: String, command: String) -> Bool {
        guard let glob = RuleGlob(pattern: name, mode: .path) else { return false }
        return CommandWords.split(command).contains { word in
            CommandWords.pathParts(word).contains { part in
                guard let base = part.split(separator: "/").last else { return false }
                return glob.matches(String(base))
            }
        }
    }

    /// Word matching for Bash. The command is split on spaces and tabs, quotes are removed, a leading `=` is removed,
    /// and every word is reduced to its basename. The pattern must match a prefix of the words from some word on.
    /// Both sides are lowercased: APFS is case-insensitive, so `RM` runs rm.
    static func bashMatches(_ pattern: String, command: String) -> Bool {
        let patternWords = pattern.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        let words = commandWords(command)
        return (0...words.count).contains { start in
            wordsMatch(patternWords[...], words[start...])
        }
    }

    /// The words of a command, lowercased and reduced to their basenames.
    static func commandWords(_ command: String) -> [String] {
        CommandWords.split(command.lowercased()).compactMap { raw -> String? in
            var word = raw
            if word.hasPrefix("=") {
                word.removeFirst()
            }
            let base = word.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
            return base.isEmpty ? nil : base
        }
    }

    private static func wordsMatch(_ pattern: ArraySlice<String>, _ words: ArraySlice<String>) -> Bool {
        guard let first = pattern.first else { return true }
        if first == "*" {
            return (0...words.count).contains { skip in
                wordsMatch(pattern.dropFirst(), words.dropFirst(skip))
            }
        }
        guard let word = words.first, wordMatches(first, word) else { return false }
        return wordsMatch(pattern.dropFirst(), words.dropFirst())
    }

    /// A trailing `*` makes a prefix; anything else must be equal.
    private static func wordMatches(_ pattern: String, _ word: String) -> Bool {
        if pattern.hasSuffix("*") {
            return word.hasPrefix(pattern.dropLast())
        }
        return word == pattern
    }

    /// The glob matches the relative path or any of its suffixes that start at a component (any depth).
    static func pathMatches(_ pattern: String, relativePath: String) -> Bool {
        guard let glob = RuleGlob(pattern: pattern, mode: .path) else { return false }
        let components = relativePath.split(separator: "/").map(String.init)
        return components.indices.contains { index in
            glob.matches(components[index...].joined(separator: "/"))
        }
    }

    // MARK: - Draft

    /// The draft of S7 (plan §6). Changing it bumps `currentDraftVersion`.
    static let draftEntries: [BlocklistEntry] = [
        // Privilege and system
        bash("sudo"), bash("su"), bash("doas"), bash("chmod"), bash("chown"), bash("chgrp"),
        bash("launchctl"), bash("defaults write"), bash("security"), bash("osascript"), bash("crontab"),
        bash("shutdown"), bash("reboot"), bash("diskutil"), bash("dd"), bash("mkfs*"),
        bash("kill"), bash("killall"), bash("pkill"),
        // Destructive
        bash("rm"), bash("rmdir"), bash("find * -delete"), bash("find * -exec"), bash("find * -execdir"),
        bash("find * -ok"), bash("find * -okdir"), bash("find * -fprint*"), bash("xargs"),
        bash("git reset --hard"), bash("git * reset --hard"), bash("git clean"), bash("git * clean"),
        bash("git push"), bash("git * push"), bash("git checkout --"), bash("git branch -D"),
        // Network and remote
        bash("curl"), bash("wget"), bash("nc"), bash("ssh"), bash("scp"), bash("sftp"), bash("rsync"),
        bash("ftp"), bash("gh"), bash("npm publish"), bash("cargo publish"), bash("pip install"),
        bash("npm install -g"), bash("brew"), bash("open"),
        // Interpreters that run code
        bash("eval"), bash("exec"), bash("source"), bash("sh"), bash("bash"), bash("zsh"),
        bash("python* -c"), bash("python* -"), bash("node -e"), bash("node -p"), bash("node --eval"),
        bash("perl -e"), bash("perl -E"), bash("ruby -e"), bash("env"), bash("npx"), bash("uvx"),
        // Flags that start an arbitrary program (npx and uvx are listed above)
        bash("rg --pre*"), bash("git grep -O*"), bash("git difftool -x*"), bash("git difftool --extcmd*"),
        bash("tar -I*"), bash("tar --use-compress-program*"), bash("npm exec"), bash("pnpm dlx"), bash("bunx"),
        // The agent control CLI (D17, R15): every call asks, so a hosted agent cannot use it unseen
        bash("Sylvr"), bash("sylvr"),
        // Tools without a pattern
        BlocklistEntry(toolName: "WebFetch"), BlocklistEntry(toolName: "WebSearch"),
        BlocklistEntry(toolName: "mcp__*"),
        // Paths, for Read and Edit
        path("Read", "**/.env*"), path("Read", "**/*.pem"), path("Read", "**/id_*"),
        path("Edit", "**/.env*"), path("Edit", "**/*.pem"), path("Edit", "**/id_*"),
        // Paths, for Edit only
        path("Edit", ".git/**"), path("Edit", ".claude/**"), path("Edit", ".mcp.json"),
        path("Edit", ".github/workflows/**"),
    ]

    private static func bash(_ pattern: String) -> BlocklistEntry {
        BlocklistEntry(toolName: "Bash", pattern: pattern)
    }

    private static func path(_ toolName: String, _ pattern: String) -> BlocklistEntry {
        BlocklistEntry(toolName: toolName, pattern: pattern)
    }
}
