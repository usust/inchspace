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
            for try await line in bytes.lines {
                try Task.checkCancellation()
                if line.isEmpty || line.hasPrefix(":") { continue }
                guard line.hasPrefix("data:") else { throw TerminalAIError.invalidResponse }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { done = true; break }
                let event = try response.receive(payload)
                if let model = event.model, !model.isEmpty, let report = reportModel {
                    await report(model)
                    reportModel = nil
                }
                if !event.text.isEmpty { continuation.yield(.text(event.text)) }
            }

            // A late error after a seemingly complete call must invalidate the entire batch.
            let calls = try response.completedCalls(done: done, previousIDs: Set(messages.compactMap(\.toolCallID)))
            try Task.checkCancellation()
            if !calls.isEmpty {
                guard !tools.isEmpty else { throw TerminalAIError.invalidResponse }
                continuation.yield(.calls(calls))
            }
        }
    }
}

/// One response contains one choice. Only its indexed function deltas can request actions.
nonisolated struct AIChatToolResponse {
    private struct Chunk: Decodable {
        struct Usage: Decodable { let total_tokens: Int? }
        struct Choice: Decodable {
            let index: Int?
            let delta: Delta?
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
            struct Function: Decodable { let name: String?, arguments: String? }
            let index: Int
            let id: String?
            let type: String?
            let function: Function?
        }
        let model: String?
        let choices: [Choice]
        let usage: Usage?
        let error: String?
    }

    private struct Partial {
        var id = ""
        var name = ""
        var arguments = ""
        var isFunction = false

        mutating func append(_ fragment: Chunk.Fragment) throws {
            if let type = fragment.type {
                guard type == "function" else { throw TerminalAIError.invalidResponse }
                isFunction = true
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
    private var finishReason: String?
    private var receivedText = false
    private var refused = false

    mutating func receive(_ payload: String) throws -> (model: String?, text: String) {
        let chunk: Chunk
        do { chunk = try JSONDecoder().decode(Chunk.self, from: Data(payload.utf8)) }
        catch {
            if let message = OpenAICompatibleProvider.providerError(from: payload) { throw TerminalAIError.provider(message) }
            throw TerminalAIError.invalidResponse
        }
        if let error = chunk.error { throw TerminalAIError.provider(error) }
        if chunk.choices.isEmpty, chunk.usage != nil { return (chunk.model, "") }
        guard finishReason == nil, chunk.choices.count == 1, let choice = chunk.choices.first,
              (choice.index ?? 0) == 0, choice.delta != nil || choice.finish_reason != nil,
              (choice.delta?.role ?? "assistant") == "assistant", choice.delta?.function_call == nil
        else { throw TerminalAIError.invalidResponse }

        let refusal = choice.delta?.refusal ?? ""
        if !refusal.isEmpty { refused = true }
        let content = choice.delta?.content ?? ""
        let text = content.isEmpty ? refusal : content
        if !text.isEmpty { receivedText = true }

        var seen = Set<Int>()
        for fragment in choice.delta?.tool_calls ?? [] {
            guard (0..<4).contains(fragment.index), seen.insert(fragment.index).inserted else { throw TerminalAIError.invalidResponse }
            try partials[fragment.index, default: Partial()].append(fragment)
        }
        if let reason = choice.finish_reason {
            guard reason == "tool_calls" || reason == "stop" else { throw TerminalAIError.invalidResponse }
            finishReason = reason
        }
        return (chunk.model, text)
    }

    /// Some Ollama versions finish function requests with `stop`. A bare [DONE] only suffices for text.
    func completedCalls(done: Bool, previousIDs: Set<String>) throws -> [AIChatToolCall] {
        guard finishReason != nil || (done && partials.isEmpty) else { throw URLError(.networkConnectionLost) }
        if partials.isEmpty {
            guard receivedText, finishReason != "tool_calls" else { throw TerminalAIError.invalidResponse }
            return []
        }
        guard !refused else { throw TerminalAIError.invalidResponse }
        var ids = previousIDs
        return try (0..<partials.count).map { index in
            guard let call = partials[index], call.isFunction, !call.id.isEmpty,
                  call.id.utf8.allSatisfy({ (33...126).contains($0) }), ids.insert(call.id).inserted,
                  call.name.range(of: #"\A[a-zA-Z0-9_-]+\z"#, options: .regularExpression) != nil,
                  (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) is [String: Any]
            else { throw TerminalAIError.invalidResponse }
            return AIChatToolCall(id: call.id, name: call.name, arguments: call.arguments)
        }
    }
}
