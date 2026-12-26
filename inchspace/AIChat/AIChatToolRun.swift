import Foundation

/// Immutable authority for this single generation. Never reconstructed from conversation history.
@MainActor
struct AIChatToolRun {
    let chat: AIChatSession
    let request: AIChatGeneration
    let model: AIChatModel
    let tools: [AIChatTool]
    let executor: any AIChatToolExecuting
    var question: String { chat.messages.dropLast().last?.content ?? "" }
}

extension AIChatStore {
    func validate(_ run: AIChatToolRun) throws {
        try Task.checkCancellation()
        guard run.request.matches(run.chat) else { throw CancellationError() }
        guard writes.error == nil else { throw AIChatError.historyUnavailable }
        guard run.chat.info.model == run.model, service?.isAvailable(run.model) == true else { throw AIChatError.unavailableModel }
        guard run.chat.assistantEnabled, toolExecutor === run.executor else {
            throw AIChatToolError.unavailable
        }
    }

    func streamWithTools(_ run: AIChatToolRun, context initial: AIChatContextBuilder,
                         provider: any AIChatToolProvider) async throws {
        var context = initial
        var exchanges: [TerminalAIProviderMessage] = []
        var ids = Set<String>()
        var performed = Set<AIChatToolAction>()
        var completedReads = Set<AIChatToolAction>()
        let chat = run.chat, request = run.request
        guard let permissions = service?.settings.chatPermissions else { throw AIChatToolError.unavailable }
        let previous = chat.messages.last?.toolRecords ?? []
        var updatedKeys = Set<String>()
        var undoRequested = false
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
                try validate(run)
                if calls == nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw TerminalAIError.invalidResponse
                }
            } catch TerminalAIError.invalidResponse {
                throw round == 0 ? AIChatToolError.invalidReply : AIChatToolError.incompleteReply
            } catch {
                let detail = error.localizedDescription.lowercased()
                let status = (error as? TerminalAIHTTPError)?.status
                if (status == 400 || status == 422 || error is TerminalAIError),
                   ["tool", "function call", "工具调用", "函数调用"].contains(where: detail.contains) {
                    throw AIChatToolError.unsupported
                }
                throw error
            }
            presentPending(in: chat, request: request)
            guard let calls else { return }
            guard !schema.isEmpty, (1...4).contains(calls.count), ids.count + calls.count <= 8 else { throw AIChatToolError.limit }
            // Validate the entire batch before the first permission or side effect.
            let actions = try calls.map { call in
                let action = try AIChatToolAction(call: call, allowed: run.tools)
                guard !call.id.isEmpty, call.id.utf8.count <= 256, ids.insert(call.id).inserted else { throw AIChatToolError.limit }
                if action.tool.isOperation {
                    guard performed.insert(action).inserted else { throw AIChatToolError.limit }
                } else if !completedReads.insert(action).inserted { throw AIChatToolError.limit }
                return action
            }
            // This request ends with a native card. Never replay the call, append a tool
            // response, or mix a local lookup with a batch that will go back to the model.
            if let lookup = actions.first(where: { $0.tool == .openBitwarden }) {
                guard actions.count == 1 else { throw AIChatToolError.invalidCall }
                try await presentBitwarden(lookup, run: run)
                return
            }
            // Multiple update calls in one model response form a single atomic plan and a single undo.
            let changes = actions.filter { $0.tool == .updateSettings }.flatMap { $0.config?.items ?? [] }
            undoRequested = undoRequested || actions.contains { $0.tool == .undoSettings }
            if undoRequested && (!changes.isEmpty || !updatedKeys.isEmpty) { throw AIChatToolError.invalidCall }
            var merged: AIChatToolAction?
            if !changes.isEmpty {
                guard changes.allSatisfy({ updatedKeys.insert($0.key).inserted }), updatedKeys.count <= 12 else { throw AIChatToolError.limit }
                var arguments = actions.first { $0.tool == .updateSettings }?.config
                arguments?.items = changes
                merged = AIChatToolAction(tool: .updateSettings, config: arguments)
            }
            for action in actions {
                if action.tool.isOperation, previous.contains(where: {
                    $0.tool.isOperation && [.completed, .submitted, .interrupted, .running, .failed].contains($0.state)
                }) { throw AIChatToolError.replay }
                if action.tool.isOperation, AIChatPermissions.previewOnly(run.question) { throw AIChatToolError.previewOnly }
                if action.tool.isConfiguration {
                    guard let configuration else { throw AIChatToolError.unavailable }
                    try configuration.validate(action.tool == .updateSettings ? merged ?? action : action, question: run.question)
                }
            }
            if let first = actions.first, permissions.needsChoice(for: run.model) {
                guard case .allow = try await consent(first, recordID: UUID(), setup: true, run: run),
                      !permissions.needsChoice(for: run.model) else { throw CancellationError() }
            }
            let local = permissions.sharing(for: run.model) == .local
            if !local {
                let replay = try zip(calls, actions).map { call, action in
                    try configuration?.sanitized(call, action: action) ?? call
                }
                let assistant = TerminalAIProviderMessage(role: "assistant", content: actions.contains { $0.tool.isConfiguration } ? "" : text,
                                                          toolCalls: replay)
                try context.reserve(Self.protocolCost(assistant))
                exchanges.append(assistant)
            }
            var batchIDs = Set<UUID>()
            var edited = false
            for (call, action) in zip(calls, actions) {
                let summary: String
                if action.tool == .updateSettings && edited {
                    summary = "已合并到本批首项配置请求。"
                } else {
                    let combined = action.tool == .updateSettings ? merged ?? action : action
                    let record = try await execute(combined, run: run)
                    if record.tool.isOperation && record.state == .completed { completedReads.removeAll() }
                    edited = edited || action.tool == .updateSettings
                    batchIDs.insert(record.id)
                    guard let result = record.summary else { throw AIChatToolError.executionFailed }
                    summary = result
                    if record.sharing == .withheld {
                        showLocalResults(run, excluding: previous)
                        return
                    }
                }
                if !local {
                    let message = TerminalAIProviderMessage(role: "tool", content: summary, toolCallID: call.id)
                    try context.reserve(Self.protocolCost(message))
                    exchanges.append(message)
                }
            }
            try validate(run)
            if local {
                showLocalResults(run, excluding: previous)
                return
            }
            if context.trimmed { chat.messages[chat.messages.count - 1].historyTrimmed = true }
            guard let action = actions.last, let last = chat.messages.last?.toolRecords?.last,
                  batchIDs.contains(last.id) else { throw AIChatToolError.invalidCall }
            // Revalidate all tool summaries being resent, including previously approved rounds.
            let summaries = exchanges.filter { $0.role == "tool" }.map(\.content)
            guard summaries.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 && TerminalAISecretRedactor.redact($0) == $0 })
            else { throw AIChatToolError.oversized }
            switch permissions.sharing(for: run.model) {
            case .ask:
                let preview = summaries.joined(separator: "\n\n")
                guard case .allow = try await consent(action, recordID: last.id, preview: preview, run: run)
                else { throw CancellationError() }
            case .local: throw CancellationError()
            case .automatic: break
            }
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

    private func presentBitwarden(_ action: AIChatToolAction, run: AIChatToolRun) async throws {
        let chat = run.chat
        guard let question = chat.messages.dropLast().last, question.role == .user else { throw AIChatToolError.invalidCall }
        guard let query = BitwardenChatLookup.keyword(suggested: action.bitwardenQuery, in: question.content) else {
            let separator = chat.messages.last?.content.isEmpty == false ? "\n\n" : ""
            receive(separator + "想查哪个网站或应用的密码？只需告诉我名称，例如「GitHub」。", in: chat, request: run.request)
            return
        }
        let localAction = AIChatToolAction(tool: .openBitwarden, bitwardenQuery: query)
        var record = AIChatToolRecord(tool: .openBitwarden)
        update(record, run: run)
        let decision = try await consent(localAction, recordID: record.id, run: run)
        guard case .allow(nil) = decision else {
            record.state = .denied
            update(record, run: run)
            throw CancellationError()
        }
        guard selected === chat else { throw CancellationError() }
        chat.bitwardenLookup = BitwardenChatLookup(query: query, recordID: record.id)
        record.state = .completed
        update(record, run: run)
    }

    func showLocalResults(_ run: AIChatToolRun, excluding previous: [AIChatToolRecord]) {
        let chat = run.chat
        guard run.request.matches(chat), let records = chat.messages.last?.toolRecords else { return }
        let summaries = records.dropFirst(previous.count).compactMap { record -> String? in
            guard let summary = record.summary else { return nil }
            if record.state == .submitted { return "已提交，尚未核实完成。" + summary }
            return summary
        }
        guard !summaries.isEmpty else { return }
        run.request.replySource = .localToolResult
        run.request.pending = ""
        chat.messages[chat.messages.count - 1].content = summaries.joined(separator: "\n\n")
    }

    func execute(_ action: AIChatToolAction, run: AIChatToolRun) async throws -> AIChatToolRecord {
        try validate(run)
        guard let permissions = service?.settings.chatPermissions else { throw AIChatToolError.unavailable }
        var record = AIChatToolRecord(tool: action.tool)
        let tool = action.tool
        var plan: AIConfigPlan?
        if tool.isConfiguration {
            guard let configuration else { throw AIChatToolError.unavailable }
            plan = try configuration.plan(action, question: run.question, chat: run.chat, preflightValues: permissions.manages)
        }
        var choices: [AIChatToolTarget]?
        var target: AIChatToolTarget?
        if permissions.manages && ![.none, .app, .zip].contains(tool.resource) {
            let available = try await run.executor.targets(for: tool)
            try validate(run)
            choices = available
            let matches = available.filter { !$0.title.isEmpty && run.question.localizedCaseInsensitiveContains($0.title) }
            if matches.count == 1 { target = matches[0] }
            else if available.count == 1 && run.question.rangeOfCharacter(from: .init(charactersIn: "「」“”\"")) == nil {
                target = available.first
            }
        }
        let needsTarget = plan?.needsSelection == true || (target == nil && tool.resource != .none)
        let review = plan?.unchanged != true && (plan?.hasRisk == true || configuration?.needsReview(action, question: run.question) == true)
        let decision = permissions.decision(for: action, question: run.question, needsTarget: needsTarget, risk: review)
        switch decision {
        case .deny: throw AIChatToolError.previewOnly
        case .execute: break
        case .select, .confirm:
            update(record, run: run)
            let result = try await consent(action, recordID: record.id, plan: plan, selectionOnly: decision == .select,
                                           choices: choices, target: target, run: run)
            guard case .allow(let chosen) = result else {
                record.state = .denied
                update(record, run: run)
                throw CancellationError()
            }
            target = chosen
        }
        guard target?.matches(action.tool) ?? (action.tool.resource == .none) else { throw AIChatToolError.staleTarget }
        record.state = .running
        run.request.setPetPhase(.executing, in: run.chat)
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
            let output: AIChatToolOutput
            if let plan, let configuration {
                let result = try await configuration.apply(plan, action: action, chat: run.chat, recordID: record.id) {
                    try self.validate(run)
                }
                guard run.request.matches(run.chat) else { throw CancellationError() }
                if let detail = result.detail { run.chat.localResults[record.id] = TerminalAISecretRedactor.redact(detail) }
                if result.localOnly { record.sharing = .withheld }
                if result.failed { record.state = .failed }
                output = .init(result.summary)
            } else {
                output = try await run.executor.execute(action, target: target)
            }
            guard run.request.matches(run.chat) else { throw CancellationError() }
            guard !output.summary.isEmpty, output.summary.utf8.count <= 1024 else { throw AIChatToolError.oversized }
            if record.state != .failed { record.state = output.submitted ? .submitted : .completed }
            record.summary = TerminalAISecretRedactor.redact(output.summary)
            if let file = output.file, action.tool == .zipClean { run.chat.files[record.id] = file }
        } catch is CancellationError { throw CancellationError() }
        catch {
            let safe = (error as? AIChatToolError) ?? .executionFailed
            record.state = .failed
            record.summary = safe.localizedDescription
        }
        if record.sharing == nil { record.sharing = .pending }
        update(record, run: run)
        if record.sharing != .withheld { try validate(run) }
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
