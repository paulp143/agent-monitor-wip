import Foundation

/// What the app decides for a request that Claude is waiting on.
public enum ClaudeRequestDecision: Sendable, Hashable {
    /// Allow the tool call. `nil` keeps the original input; a value replaces it (`updatedInput`).
    case allow(updatedInput: JSONValue?)
    /// Deny the tool call with a message for Claude.
    case deny(message: String)
    /// Answer an `AskUserQuestion`: question text to answer label, sent as `updatedInput.answers`.
    case answer([String: String])
}

/// Error while encoding a line for Claude's stdin.
enum ClaudeInputError: Error, Sendable, Hashable {
    /// An answer needs the original input as a JSON object to add `answers` to.
    case inputIsNotObject
}

/// One line for Claude's stdin (`--input-format stream-json`). The shapes equal the recorded `in` lines (S0).
enum ClaudeInput: Sendable, Hashable {
    case userMessage(String)
    case controlResponse(requestId: String, decision: ClaudeRequestDecision, originalInput: JSONValue)
    case interrupt(requestId: String)
    /// Switches the model of the live process (`set_model`, S8 T0 check 3). `model` is a `ClaudeModel` alias.
    case setModel(requestId: String, model: String)

    /// One compact JSON object as a string, without a line terminator.
    /// - Throws: `ClaudeInputError.inputIsNotObject` for an answer whose original input is not an object.
    func line() throws -> String {
        let value: JSONValue
        switch self {
        case .userMessage(let text):
            let block = JSONValue.object(["type": .string("text"), "text": .string(text)])
            value = .object([
                "type": .string("user"),
                "message": .object(["role": .string("user"), "content": .array([block])]),
            ])
        case .controlResponse(let requestId, let decision, let originalInput):
            let response: JSONValue
            switch decision {
            case .allow(let updatedInput):
                response = .object(["behavior": .string("allow"), "updatedInput": updatedInput ?? originalInput])
            case .deny(let message):
                response = .object(["behavior": .string("deny"), "message": .string(message)])
            case .answer(let answers):
                guard case .object(var input) = originalInput else { throw ClaudeInputError.inputIsNotObject }
                input["answers"] = .object(answers.mapValues { JSONValue.string($0) })
                response = .object(["behavior": .string("allow"), "updatedInput": .object(input)])
            }
            value = .object([
                "type": .string("control_response"),
                "response": .object([
                    "subtype": .string("success"),
                    "request_id": .string(requestId),
                    "response": response,
                ]),
            ])
        case .interrupt(let requestId):
            value = .object([
                "type": .string("control_request"),
                "request_id": .string(requestId),
                "request": .object(["subtype": .string("interrupt")]),
            ])
        case .setModel(let requestId, let model):
            value = .object([
                "type": .string("control_request"),
                "request_id": .string(requestId),
                "request": .object(["subtype": .string("set_model"), "model": .string(model)]),
            ])
        }
        return String(decoding: try value.serialized(), as: UTF8.self)
    }
}
