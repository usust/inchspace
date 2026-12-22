import Foundation

nonisolated protocol AIChatToolProvider: TerminalAIProvider {
    func streamTools(messages: [TerminalAIProviderMessage], tools: [AIChatToolSchema]) -> AsyncThrowingStream<AIChatToolEvent, Error>
}

nonisolated enum AIChatToolEvent: Sendable {
    case text(String)
    case calls([AIChatToolCall])
}

nonisolated struct AIChatToolCall: Sendable, Equatable, Encodable {
    let id: String
    let name: String
    let arguments: String

    private enum CodingKeys: String, CodingKey { case id, type, function }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode("function", forKey: .type)
        try container.encode(["name": name, "arguments": arguments], forKey: .function)
    }
}

extension OpenAICompatibleProvider: AIChatToolProvider {
    func streamTools(messages: [TerminalAIProviderMessage], tools: [AIChatToolSchema]) -> AsyncThrowingStream<AIChatToolEvent, Error> {
        responseStream(messages: messages, tools: tools) { bytes, continuation in
            var response = AIChatToolResponse()
            var reportModel = onResponseModel
            var done = false
            var document = ""
            var streaming = false
            for try await line in bytes.lines {
                try Task.checkCancellation()
                // Some compatible endpoints ignore stream=true. Consume exactly one complete
                // JSON response from this POST, never retry the request or parse model prose.
                if !streaming, bytes.task.response?.mimeType == "application/json",
                   !document.isEmpty || line.trimmingCharacters(in: .whitespaces).hasPrefix("{") {
                    guard document.utf8.count + line.utf8.count < 1_048_576 else { throw TerminalAIError.invalidResponse }
                    document += line + "\n"
                    continue
                }
                if line.isEmpty || line.hasPrefix(":") { continue }
                streaming = true
                if line.hasPrefix("id:") || line.hasPrefix("retry:") { continue }
                if line.hasPrefix("event:") {
                    let kind = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    guard ["", "message", "chat.completion.chunk", "chat.completion"].contains(kind) else {
                        throw TerminalAIError.invalidResponse
                    }
                    continue
                }
                guard line.hasPrefix("data:") else { throw TerminalAIError.invalidResponse }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload.isEmpty { continue }
                if payload == "[DONE]" { done = true; break }
                let event = try response.receive(payload)
                if let model = event.model, !model.isEmpty, let report = reportModel {
                    await report(model)
                    reportModel = nil
                }
                if !event.text.isEmpty { continuation.yield(.text(event.text)) }
            }
            if !document.isEmpty {
                let event = try response.receive(document, completeDocument: true)
                if let model = event.model, !model.isEmpty { await reportModel?(model) }
                if !event.text.isEmpty { continuation.yield(.text(event.text)) }
            }

            // A late error after a seemingly complete call must invalidate the entire batch.
            let calls = try response.completedCalls(done: done, previousIDs: Set(messages.compactMap(\.toolCallID)), tools: tools)
            try Task.checkCancellation()
            if !calls.isEmpty {
                guard !tools.isEmpty else { throw TerminalAIError.invalidResponse }
                continuation.yield(.calls(calls))
            }
        }
    }
}

/// Only structured calls from a single assistant choice can request actions.
nonisolated struct AIChatToolResponse {
    private struct Chunk: Decodable {
        struct Usage: Decodable { let total_tokens: Int? }
        struct Choice: Decodable {
            let index: Int?
            let delta: Delta?
            let message: Delta?
            let finish_reason: String?
        }
        struct Delta: Decodable {
            let role: String?
            let content: String?
            let refusal: String?
            let tool_calls: [Fragment]?
            let function_call: String?
        }
        struct Fragment: Decodable {
            struct Function: Decodable {
                let name: String?
                let arguments: String?

                private enum CodingKeys: CodingKey { case name, arguments }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    name = try container.decodeIfPresent(String.self, forKey: .name)
                    // Some gateways send {} instead of the string "{}". Never re-encode a
                    // nonempty object, as that could hide duplicate keys from the validator.
                    if let text = try? container.decode(String.self, forKey: .arguments) {
                        arguments = text
                    } else if let object = try container.decodeIfPresent([String: String].self, forKey: .arguments) {
                        guard object.isEmpty else { throw TerminalAIError.invalidResponse }
                        arguments = "{}"
                    } else { arguments = nil }
                }
            }
            let index: Int?
            let id: String?
            let type: String?
            let function: Function?

            var hasIdentity: Bool { !(id ?? "").isEmpty || !(function?.name ?? "").isEmpty }
        }
        let model: String?
        let object: String?
        let choices: [Choice]
        let usage: Usage?
        let error: String?
    }

    private struct Partial: Equatable {
        var id = ""
        var name = ""
        var arguments = ""

        mutating func append(_ fragment: Chunk.Fragment) throws {
            // Krill repeats id, name and type as empty strings on argument-only deltas.
            if let type = fragment.type, type != "function" {
                guard type.isEmpty, !id.isEmpty, !name.isEmpty, !fragment.hasIdentity,
                      fragment.function?.arguments != nil else { throw TerminalAIError.invalidResponse }
            }
            id += fragment.id ?? ""
            name += fragment.function?.name ?? ""
            arguments += fragment.function?.arguments ?? ""
            guard id.utf8.count <= 256, name.utf8.count <= 64, arguments.utf8.count <= 4096 else {
                throw TerminalAIError.invalidResponse
            }
        }
    }

    private var partials: [Int: Partial] = [:]
    private var unindexed = false
    private var finishReason: String?
    private var receivedText = false
    private var refused = false
    private var receivedDelta = false
    private var receivedSnapshot = false

    mutating func receive(_ payload: String, completeDocument: Bool = false) throws -> (model: String?, text: String) {
        let chunk: Chunk
        do { chunk = try JSONDecoder().decode(Chunk.self, from: Data(payload.utf8)) }
        catch {
            if let message = OpenAICompatibleProvider.providerError(from: payload) { throw TerminalAIError.provider(message) }
            throw TerminalAIError.invalidResponse
        }
        if let error = chunk.error { throw TerminalAIError.provider(error) }
        if completeDocument {
            guard chunk.object == "chat.completion", chunk.choices.first?.message != nil else { throw TerminalAIError.invalidResponse }
        }
        if chunk.choices.isEmpty, chunk.usage != nil { return (chunk.model, "") }
        guard chunk.choices.count == 1, let choice = chunk.choices.first, (choice.index ?? 0) == 0 else {
            throw TerminalAIError.invalidResponse
        }
        if let message = choice.message {
            let text = try receiveSnapshot(message, choice: choice, object: chunk.object)
            return (chunk.model, text)
        }
        guard finishReason == nil, choice.delta != nil || choice.finish_reason != nil,
              (choice.delta?.role ?? "assistant") == "assistant", choice.delta?.function_call == nil
        else { throw TerminalAIError.invalidResponse }
        receivedDelta = true

        let refusal = choice.delta?.refusal ?? ""
        if !refusal.isEmpty { refused = true }
        let content = choice.delta?.content ?? ""
        let text = content.isEmpty ? refusal : content
        if !text.isEmpty { receivedText = true }

        let fragments = choice.delta?.tool_calls ?? []
        var seen = Set<Int>()
        for fragment in fragments {
            let index = fragment.index ?? 0
            if fragment.index == nil { unindexed = true }
            if unindexed {
                // Without an index only one call is unambiguous. Subsequent fragments
                // may supply arguments, never a second identity or another call.
                guard fragments.count == 1, index == 0, partials.keys.allSatisfy({ $0 == 0 })
                else { throw TerminalAIError.invalidResponse }
                if partials[0] != nil && fragment.hasIdentity { throw TerminalAIError.invalidResponse }
            }
            guard (0..<4).contains(index), seen.insert(index).inserted else { throw TerminalAIError.invalidResponse }
            try partials[index, default: Partial()].append(fragment)
        }
        if let reason = choice.finish_reason, !reason.isEmpty {
            guard reason == "tool_calls" || reason == "stop" else { throw TerminalAIError.invalidResponse }
            finishReason = reason
        }
        return (chunk.model, text)
    }

    private mutating func receiveSnapshot(_ message: Chunk.Delta, choice: Chunk.Choice, object: String?) throws -> String {
        guard !receivedSnapshot, choice.delta == nil, message.role == "assistant", message.function_call == nil,
              let reason = choice.finish_reason, reason == "tool_calls" || reason == "stop",
              finishReason == nil || finishReason == reason else { throw TerminalAIError.invalidResponse }
        receivedSnapshot = true
        finishReason = reason
        let calls = message.tool_calls ?? []
        if !partials.isEmpty {
            // A gateway may include one snapshot after the finish delta. It must confirm
            // exactly what streamed, including all identities and arguments.
            guard (message.refusal ?? "").isEmpty, calls.count == partials.count else { throw TerminalAIError.invalidResponse }
        } else if !calls.isEmpty {
            guard !receivedDelta, object == "chat.completion", reason == "tool_calls", calls.count <= 4,
                  (message.refusal ?? "").isEmpty, calls.allSatisfy({ $0.type == "function" }) else {
                throw TerminalAIError.invalidResponse
            }
        }
        for (index, call) in calls.enumerated() {
            var snapshot = Partial()
            try snapshot.append(call)
            guard (call.index ?? index) == index, !receivedDelta || snapshot == partials[index] else {
                throw TerminalAIError.invalidResponse
            }
            if !receivedDelta { partials[index] = snapshot }
        }
        guard !receivedText else { return "" }
        let content = message.content ?? ""
        let text = content.isEmpty ? message.refusal ?? "" : content
        receivedText = !text.isEmpty
        return text
    }

    /// Some Ollama versions finish function requests with `stop`. A bare [DONE] only suffices for text.
    func completedCalls(done: Bool, previousIDs: Set<String>, tools: [AIChatToolSchema]) throws -> [AIChatToolCall] {
        guard finishReason != nil || (done && partials.isEmpty) else { throw URLError(.networkConnectionLost) }
        if partials.isEmpty {
            guard receivedText, finishReason != "tool_calls" else { throw TerminalAIError.invalidResponse }
            return []
        }
        guard !refused else { throw TerminalAIError.invalidResponse }
        var ids = previousIDs
        return try (0..<partials.count).map { index in
            guard var call = partials[index], !call.id.isEmpty,
                  call.id.utf8.allSatisfy({ (33...126).contains($0) }), ids.insert(call.id).inserted,
                  call.name.range(of: #"\A[a-zA-Z0-9_-]+\z"#, options: .regularExpression) != nil
            else { throw TerminalAIError.invalidResponse }
            // Empty fragments are common at the beginning of an argument stream. Only
            // normalize after a valid finish, using the schemas sent in this very request.
            if call.arguments.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n")).isEmpty,
               tools.contains(where: { $0.acceptsEmptyArguments(named: call.name) }) {
                call.arguments = "{}"
            }
            guard (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) is [String: Any]
            else { throw TerminalAIError.invalidResponse }
            return AIChatToolCall(id: call.id, name: call.name, arguments: call.arguments)
        }
    }
}
