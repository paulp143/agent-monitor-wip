# Statement of Intent: agent-monitor-whip

Status: confirmed (explicit "yes" from the user)

## Outcome
A native Mac app (Swift/SwiftUI) that shows all running Claude Code and Antigravity (`agy`) agents in a list by project, marks the agent that the user currently needs, and takes them directly to that agent. The user controls the agents through a chat view with rendered Markdown.

## User
The user themselves, as a solo developer who runs several agents in parallel across different projects.

## Why now
The user loses track of parallel agents and misses when an agent is waiting for them. Missing it is worse than a false alarm.

## Success
- The app immediately shows all agents with their status.
- When an approval request comes in, a macOS notification appears. The user responds or approves directly.
- Chats are kept after the app is closed and can be resumed.

## Constraint
- Zero setup per tool: the monitor starts and hosts the agents itself (as child processes in structured mode, see [D1](../spec/v1-decisions.md)), no hooks or configuration per tool.
- Dangerous actions always ask. There is a fixed blocklist that cannot be bypassed even by auto rules. It is preset and can only be extended, not shrunk.

## Version 1 scope
- Tools: Claude Code and Antigravity (`agy`)
- Organization: flat list of all sessions, grouped by project, freely nameable chats
- Chat view with rendered Markdown. Tool calls, thinking steps, diffs and todos are collapsible.
- Approvals via button, with optional auto rules per agent or project and a fixed blocklist
- Send text to agents, start and stop agents
- Save and resume sessions
- macOS notifications

## Out of scope (Version 1)
- Web dashboard on localhost (follows later, with notifications)
- Pipeline automation (plan, review, build, launch) and ticket level
- Codex
- Gemini CLI (deprecated)
- VS Code extension (follows later as a second access path)
- Cloud sync, team features

## Open (for the spec)
- Exact interface of the Antigravity CLI (`agy`): whether and how it delivers structured output and approvals.
- Concrete content of the blocklist.
- Storage format for sessions and history.
