import Foundation

/// Where an error item comes from: the CLI (`agentError`) or the host (`hostNotice`, `launchFailed`). Only the host
/// origin is shown with the host's own text, so a CLI error cannot pass as a host notice by using a host code.
public enum NoticeOrigin: Sendable, Hashable {
    case agent, host
}

/// One entry of the chat. Built by folding the session log in order (see `Transcript`).
public enum TranscriptItem: Sendable, Hashable, Identifiable {
    /// `skill` labels a message that ran a project skill (S8); `text` is the prompt that was sent. `control` marks a
    /// message that came through the control channel (D17).
    case user(id: Int, text: String, isSynthetic: Bool, skill: SkillUse?, control: ControlOrigin?)
    /// A model switch of the session, shown as a line in the chat (S8).
    case modelChange(id: Int, from: String?, to: String)
    case assistant(id: Int, markdown: String)
    case thinking(id: Int, text: String)
    /// A tool call and, once it arrives, its result (paired by the tool call id).
    case tool(id: Int, call: ToolCall, result: ToolResult?)
    /// A permission request. `superseded` is set when a tool result, a turn end or a process exit arrived for it
    /// without a resolution.
    case permission(id: Int, request: PermissionRequest, resolution: RequestResolution?, superseded: Bool)
    case question(id: Int, question: UserQuestion, resolution: RequestResolution?, superseded: Bool)
    case turnEnd(id: Int, end: TurnEnd)
    /// An error. `code` is the `AgentError.code` of the CLI, or a `HostNoticeCode` raw value for a host failure.
    /// `origin` tells the two apart; the code alone does not.
    case error(id: Int, message: String, code: String?, origin: NoticeOrigin)
    case lifecycle(id: Int, code: LifecycleNoticeCode)
    /// Consecutive stderr and unknown events.
    case diagnostics(id: Int, lines: [String])

    public var id: Int {
        switch self {
        case .user(let id, _, _, _, _), .modelChange(let id, _, _), .assistant(let id, _), .thinking(let id, _), .tool(let id, _, _),
             .permission(let id, _, _, _), .question(let id, _, _, _), .turnEnd(let id, _), .error(let id, _, _, _),
             .lifecycle(let id, _), .diagnostics(let id, _):
            id
        }
    }
}

/// The chat of one session, folded from its records in log order.
///
/// `latestPlan` is the last `plan` event (D9). Claude Code sends none in stream-json mode, so it stays nil for Claude.
public struct Transcript: Sendable, Hashable {
    public private(set) var items: [TranscriptItem]
    public private(set) var latestPlan: Plan?
    private var nextID: Int
    /// Index into `items` of the first tool item with each call id, as `applyToolResult` pairs results (#8).
    private var toolIndex: [String: Int] = [:]
    /// Index into `items` of the permission or question item with each request id.
    private var requestIndex: [String: Int] = [:]
    /// Indices of the permission and question items that are neither resolved nor superseded. A turn end or a process
    /// exit supersedes these; a result for their tool call supersedes them. Keeps every fold step independent of the
    /// size of the chat (#8).
    private var openRequests: Set<Int> = []

    public init() {
        self.items = []
        self.latestPlan = nil
        self.nextID = 1
    }

    /// Applies one record. Records must come in log order.
    public mutating func append(_ record: AgentEventRecord) {
        switch record.event {
        case .sessionInfo, .rateLimit:
            break
        case .userMessage(let message):
            add { .user(id: $0, text: message.text, isSynthetic: message.isSynthetic, skill: message.skill, control: message.control) }
        case .assistantText(let text):
            add { .assistant(id: $0, markdown: text.text) }
        case .thinking(let thinking):
            add { .thinking(id: $0, text: thinking.text) }
        case .toolCall(let call):
            add { .tool(id: $0, call: call, result: nil) }
        case .toolResult(let result):
            applyToolResult(result)
        case .plan(let plan):
            latestPlan = plan
        case .permissionRequest(let request):
            guard !containsRequest(request.id) else { return }
            add { .permission(id: $0, request: request, resolution: nil, superseded: false) }
        case .question(let question):
            guard !containsRequest(question.id) else { return }
            add { .question(id: $0, question: question, resolution: nil, superseded: false) }
        case .requestResolved(let resolution):
            applyResolution(resolution)
        case .turnEnded(let end):
            supersedeUnresolvedRequests()
            add { .turnEnd(id: $0, end: end) }
        case .agentError(let error):
            add { .error(id: $0, message: error.message, code: error.code, origin: .agent) }
        case .hostNotice(let notice):
            add { .error(id: $0, message: notice.message, code: notice.code, origin: .host) }
        case .stderr(let line):
            appendDiagnostics(line.text)
        case .processStarted:
            add { .lifecycle(id: $0, code: .processStarted) }
        case .modelChanged(let change):
            add { .modelChange(id: $0, from: change.from, to: change.to) }
        case .stopRequested:
            add { .lifecycle(id: $0, code: .stopRequested) }
        case .processExited:
            supersedeUnresolvedRequests()
            add { .lifecycle(id: $0, code: .processExited) }
        case .launchFailed(let failure):
            add { .error(id: $0, message: failure.message, code: HostNoticeCode.launchFailed.rawValue, origin: .host) }
        case .unknown(let unknown):
            appendDiagnostics("unknown event: \(unknown.type ?? "none")")
        }
    }

    // MARK: - Helpers

    private mutating func add(_ make: (Int) -> TranscriptItem) {
        let id = nextID
        nextID += 1
        let index = items.count
        let item = make(id)
        items.append(item)
        register(item, at: index)
    }

    private mutating func register(_ item: TranscriptItem, at index: Int) {
        switch item {
        case .tool(_, let call, _):
            if toolIndex[call.id] == nil {
                toolIndex[call.id] = index
            }
        case .permission(_, let request, let resolution, let superseded):
            requestIndex[request.id] = index
            if resolution == nil, !superseded {
                openRequests.insert(index)
            }
        case .question(_, let question, let resolution, let superseded):
            requestIndex[question.id] = index
            if resolution == nil, !superseded {
                openRequests.insert(index)
            }
        default:
            break
        }
    }

    private mutating func appendDiagnostics(_ line: String) {
        if case .diagnostics(let id, let lines) = items.last {
            items[items.count - 1] = .diagnostics(id: id, lines: lines + [line])
        } else {
            add { .diagnostics(id: $0, lines: [line]) }
        }
    }

    private mutating func applyToolResult(_ result: ToolResult) {
        if let index = toolIndex[result.toolCallId], case .tool(let id, let call, _) = items[index] {
            items[index] = .tool(id: id, call: call, result: result)
        } else {
            appendDiagnostics("tool result without a call: \(result.toolCallId)")
        }
        for index in openRequests {
            switch items[index] {
            case .permission(let id, let request, nil, false) where request.toolCallId == result.toolCallId:
                items[index] = .permission(id: id, request: request, resolution: nil, superseded: true)
                openRequests.remove(index)
            case .question(let id, let question, nil, false) where question.toolCallId == result.toolCallId:
                items[index] = .question(id: id, question: question, resolution: nil, superseded: true)
                openRequests.remove(index)
            default:
                break
            }
        }
    }

    private mutating func applyResolution(_ resolution: RequestResolution) {
        guard let index = requestIndex[resolution.requestId] else { return }
        switch items[index] {
        case .permission(let id, let request, nil, let superseded):
            items[index] = .permission(id: id, request: request, resolution: resolution, superseded: superseded)
            openRequests.remove(index)
        case .question(let id, let question, nil, let superseded):
            items[index] = .question(id: id, question: question, resolution: resolution, superseded: superseded)
            openRequests.remove(index)
        default:
            break
        }
    }

    private mutating func supersedeUnresolvedRequests() {
        for index in openRequests {
            switch items[index] {
            case .permission(let id, let request, nil, false):
                items[index] = .permission(id: id, request: request, resolution: nil, superseded: true)
            case .question(let id, let question, nil, false):
                items[index] = .question(id: id, question: question, resolution: nil, superseded: true)
            default:
                break
            }
        }
        openRequests = []
    }

    private func containsRequest(_ requestId: String) -> Bool {
        requestIndex[requestId] != nil
    }
}
