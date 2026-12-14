import Foundation

/// Immutable authority for this single generation. Never reconstructed from conversation history.
@MainActor
struct AIChatToolRun {
    let chat: AIChatSession
    let request: AIChatGeneration
    let model: AIChatModel
    let mode: AIChatMode
    let tools: [AIChatTool]
    let executor: any AIChatToolExecuting
}

extension AIChatStore {
    func validate(_ run: AIChatToolRun) throws {
        try Task.checkCancellation()
        guard run.request.matches(run.chat) else { throw CancellationError() }
        guard writes.error == nil else { throw AIChatError.historyUnavailable }
        guard run.chat.info.model == run.model, service?.isAvailable(run.model) == true else { throw AIChatError.unavailableModel }
        guard run.chat.mode == run.mode, run.chat.availableTools == run.tools, toolExecutor === run.executor else {
            throw AIChatToolError.unavailable
        }
    }

    func streamWithTools(_ run: AIChatToolRun, context initial: AIChatContextBuilder,
                         provider: any AIChatToolProvider) async throws {
        var context = initial
        var exchanges: [TerminalAIProviderMessage] = []
        var ids = Set<String>()
        var performed = Set<AIChatToolAction>()
        let chat = run.chat, request = run.request
        // After four batches or eight calls, request a final answer without further functions.
        for round in 0...4 {
            try validate(run)
            let schema = round < 4 && ids.count < 8 ? context.schemas : []
            var text = ""
            var calls: [AIChatToolCall]?
            do {
                for try await event in provider.streamTools(messages: context.messages + exchanges, tools: schema) {
                    try validate(run)
                    guard calls == nil else { throw AIChatToolError.invalidCall }
                    switch event {
                    case .text(let fragment):
                        if text.isEmpty, round > 0, !fragment.isEmpty, chat.messages.last?.content.isEmpty == false {
                            receive("\n\n", in: chat, request: request)
                        }
                        text += fragment
                        receive(fragment, in: chat, request: request)
                    case .calls(let batch): calls = batch
                    }
                }
            } catch TerminalAIError.invalidResponse where round > 0 {
                throw AIChatToolError.incompleteReply
            } catch {
                let detail = error.localizedDescription.lowercased()
                let status = (error as? TerminalAIHTTPError)?.status
                if (status == 400 || status == 422 || error is TerminalAIError),
                   ["tool", "function call", "工具调用", "函数调用"].contains(where: detail.contains) {
                    throw AIChatToolError.unsupported
                }
                throw error
            }
            try validate(run)
            presentPending(in: chat, request: request)
            guard let calls else {
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    if round > 0 { throw AIChatToolError.incompleteReply }
                    throw TerminalAIError.invalidResponse
                }
                return
            }
            guard !schema.isEmpty, (1...4).contains(calls.count), ids.count + calls.count <= 8 else { throw AIChatToolError.limit }
            // Validate the entire batch before the first permission or side effect.
            let actions = try calls.map { call in
                let action = try AIChatToolAction(call: call, allowed: run.tools)
                guard !call.id.isEmpty, call.id.utf8.count <= 256, ids.insert(call.id).inserted,
                      performed.insert(action).inserted else { throw AIChatToolError.limit }
                return action
            }
            let assistant = TerminalAIProviderMessage(role: "assistant", content: text, toolCalls: calls)
            try context.reserve(Self.protocolCost(assistant))
            exchanges.append(assistant)
            var batchIDs = Set<UUID>()
            for (call, action) in zip(calls, actions) {
                let record = try await execute(action, run: run)
                batchIDs.insert(record.id)
                guard let summary = record.summary else { throw AIChatToolError.executionFailed }
                let message = TerminalAIProviderMessage(role: "tool", content: summary, toolCallID: call.id)
                try context.reserve(Self.protocolCost(message))
                exchanges.append(message)
            }
            try validate(run)
            if context.trimmed { chat.messages[chat.messages.count - 1].historyTrimmed = true }
            guard let action = actions.last, let last = chat.messages.last?.toolRecords?.last,
                  batchIDs.contains(last.id) else { throw AIChatToolError.invalidCall }
            // Later requests replay the whole protocol group. Show *all* results that will
            // go out again, including ones approved only for the preceding request.
            let preview = exchanges.filter { $0.role == "tool" }.map(\.content).joined(separator: "\n\n")
            let decision = try await consent(action, recordID: last.id, preview: preview, run: run)
            guard case .allow = decision else { throw CancellationError() }
            try validate(run)
            let index = chat.messages.count - 1
            if var records = chat.messages[index].toolRecords {
                for i in records.indices where batchIDs.contains(records[i].id) { records[i].sharing = .permitted }
                chat.messages[index].toolRecords = records
                save(chat, changes: [chat.messages[index]])
            }
        }
        throw AIChatToolError.limit
    }

    private static func protocolCost(_ message: TerminalAIProviderMessage) throws -> Int {
        AIChatContextBuilder.cost(String(decoding: try JSONEncoder().encode(message), as: UTF8.self))
    }

    private func execute(_ action: AIChatToolAction, run: AIChatToolRun) async throws -> AIChatToolRecord {
        try validate(run)
        var record = AIChatToolRecord(tool: action.tool)
        update(record, run: run)
        let decision = try await consent(action, recordID: record.id, run: run)
        guard case .allow(let target) = decision else {
            record.state = .denied
            update(record, run: run)
            throw CancellationError()
        }
        guard target?.matches(action.tool) ?? (action.tool.resource == .none) else { throw AIChatToolError.staleTarget }
        record.state = .running
        update(record, run: run)
        // Persist intent before any side effect. Recovery marks an interrupted operation as uncertain.
        await writes.flush()
        try validate(run)
        let timeout = toolTimeout
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard run.request.matches(run.chat) else { return }
            run.request.task?.cancel()
            self?.finish(run.chat, request: run.request, state: .failed, error: AIChatToolError.timeout.localizedDescription)
        }
        defer { timer.cancel() }
        do {
            let output = try await run.executor.execute(action, target: target)
            guard run.request.matches(run.chat) else { throw CancellationError() }
            guard !output.summary.isEmpty, output.summary.utf8.count <= 1024 else { throw AIChatToolError.oversized }
            record.state = output.submitted ? .submitted : .completed
            record.summary = TerminalAISecretRedactor.redact(output.summary)
            if let file = output.file, action.tool == .zipClean { run.chat.files[record.id] = file }
        } catch is CancellationError { throw CancellationError() }
        catch {
            let safe = (error as? AIChatToolError) ?? .executionFailed
            record.state = .failed
            record.summary = safe.localizedDescription
        }
        record.sharing = .pending
        update(record, run: run)
        try validate(run)
        return record
    }

    private func update(_ record: AIChatToolRecord, run: AIChatToolRun) {
        let chat = run.chat
        guard run.request.matches(chat) else { return }
        let index = chat.messages.count - 1
        var records = chat.messages[index].toolRecords ?? []
        if let offset = records.firstIndex(where: { $0.id == record.id }) { records[offset] = record }
        else { records.append(record) }
        chat.messages[index].toolRecords = records
        save(chat, changes: [chat.messages[index]])
    }
}
