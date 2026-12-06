# Project configuration (`.sylvr/`, S8)

Binding: D6, D10, D13, D16 (`v1-decisions.md`). Read by Core, never by the CLI. Everything here is checked against the
canonical project root (D10); a symlink that leaves the project, a `..` and an absolute entry are refused.

## Files

| Path | Content | Limit | Notes |
|---|---|---|---|
| `<project>/.sylvr/instructions.md` | Free text, UTF-8 | 50 KB | Whitespace-only counts as absent. |
| `<project>/.sylvr/context.json` | `{"formatVersion": 1, "files": ["docs/arch.md"]}` | 64 KB | Other versions and invalid JSON give the issue `contextListCorrupt` and no files. |
| `<project>/.sylvr/skills/<name>/SKILL.md` | Skill with a `key: value` frontmatter | 50 KB | Folder name = `name`, `[a-z0-9-]{1,64}`. |

A symlinked `.sylvr` is never written (`ProjectConfigWriteError.symlinkedSylvr`).

## Context files

- Entries are relative paths, read by `ProjectFileReader` (`RealpathResolver`, `O_NOFOLLOW`). Refused: outside the
  canonical root (also through a symlink or a dangling one), not a regular file, not UTF-8, larger than the budget, a
  file that contains the closing tag `</sylvr-context>`, or a Read path of the blocklist.
- The blocklist check always uses the draft's Read paths (`**/.env*`, `**/*.pem`, `**/id_*`) and the user's confirmed
  list. A missing or unreadable user list does not lift the draft.
- Budget: 200 KB for all included files together, in list order. A file that does not fit the rest is skipped whole
  (`overBudget`); a later smaller file may still fit. Nothing is truncated.
- The prompt text: the instructions, then a fixed English preface, then each included file as
  `<sylvr-context path="…">` … `</sylvr-context>`. The output is deterministic.

## Skills

- `SkillParser` checks the frontmatter between two `---` lines. Allowed keys: `name`, `description`, `argument-hint`,
  `license`, `version`. `allowed-tools`, `allowedTools`, `hooks`, `permissions`, `model`, `context`, `agent` and `mcp*`
  refuse the skill (`forbiddenKey`). Any other key refuses it (`unknownKey`). Keys compare exactly. Continuation lines,
  duplicate keys and a missing frontmatter refuse it (`badFrontmatter`). `name` must equal the folder name
  (`nameMismatch`). Refused skills are shown with their reason, never stripped.
- Only passing skills are offered. Supporting files are not sent; the CLI may read them through the approvals.
- `SkillExpander`: a message `/name arguments` whose name is a passing skill becomes the preface
  `Skill "name" (from .sylvr/skills/name/SKILL.md):` and the body with `$ARGUMENTS` replaced by the arguments (the rest
  of the message, trimmed). `!` followed by a backtick stays text. An unknown name is sent unchanged.
- The message keeps the expanded prompt as `text` and the `SkillUse` as its label.

## Trust

- The digest is SHA-256 over the composed prompt text (or its absence) and over each passing skill in name order
  (`name` and the bytes of `SKILL.md`). Each field is prefixed with its byte length.
- A session with project content asks first (`TrustSheet`) unless the digest is approved for the project in
  `<root>/project-trust.json` (D6, `storage.md`). A changed instruction, context file or skill changes the digest and
  asks again. Skills are offered only while the current digest is approved.
- The stored prompt file is passed on resume. If it is missing, the text is composed again and passed only if its digest
  equals the one stored with the session (`instructionsDigest`); otherwise the session starts without instructions and
  `host.instructionsNotApplied` is published.

## Changes

Changed instructions and context apply to new sessions only (the CLI keeps the system prompt of a session, D16).
