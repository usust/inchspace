import Foundation

@MainActor
final class AIChatGeneration {
    enum PetPhase: String { case thinking = "AI 正在思考", writing = "AI 正在回答", executing = "AI 正在执行工具", waiting = "AI 等待确认" }
    enum ReplySource: Equatable { case model, localToolResult, localUndo }
    enum ReplyNotification: Equatable { case modelReply, localToolResult, localUndo, submitted }
    private(set) var petPhase = PetPhase.thinking
    var replySource = ReplySource.model

    func setPetPhase(_ phase: PetPhase, in chat: AIChatSession) {
        guard matches(chat), phase != petPhase else { return }
        petPhase = phase
        PetTaskSources.shared.aiChanged(chat)
    }

    let requestID = UUID()
    let conversationID: UUID
    let messageID: UUID
    let usesTools: Bool
    var task: Task<Void, Never>?
    var displayTask: Task<Void, Never>?
    var pending = ""
    var pickedTargets: [String: AIConfigTarget] = [:]
    var checkpoint: Task<Void, Never>?

    init(conversationID: UUID, messageID: UUID, usesTools: Bool = false) {
        self.conversationID = conversationID
        self.messageID = messageID
        self.usesTools = usesTools
    }

    func matches(_ chat: AIChatSession) -> Bool {
        chat.id == conversationID && chat.generation?.requestID == requestID && chat.messages.last?.id == messageID
    }

    func replyNotification(for reply: AIChatMessage, state: AIChatMessage.State) -> ReplyNotification? {
        guard state == .complete, !reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        switch replySource {
        case .localToolResult: return .localToolResult
        case .localUndo: return .localUndo
        case .model:
            return reply.toolRecords?.contains { [.submitted, .interrupted].contains($0.state) } == true
                ? .submitted : .modelReply
        }
    }
}

extension AIChatStore {
    func send(_ chat: AIChatSession, bitwardenUnlockID: UUID? = nil, localVaultAvailable: Bool = false) {
        let text = chat.info.draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        startReply(in: chat, question: AIChatMessage(sequence: chat.info.messageCount + 1, role: .user, content: text),
                   replacing: false, bitwardenUnlockID: bitwardenUnlockID, localVaultAvailable: localVaultAvailable)
    }

    func regenerate(_ chat: AIChatSession) {
        guard let reply = chat.messages.last, reply.role == .assistant, !reply.isLocalBitwardenReply, !reply.isLocalUndo,
              let user = chat.messages.dropLast().last, user.role == .user else { return }
        startReply(in: chat, question: user, replacing: true)
    }

    /// The user clicked Undo. No provider, service availability, or new permission grant is needed.
    func undoConfiguration(_ recordID: UUID, in chat: AIChatSession) {
        guard selected === chat, chat.generation == nil, !chat.info.isGenerating, !chat.needsPage,
              let configuration, writes.error == nil, chat.configUndo?.recordID == recordID else { return }
        let action = AIChatToolAction(tool: .undoSettings)
        let question = AIChatMessage(sequence: chat.info.messageCount + 1, role: .user, content: "撤销刚才的配置修改")
        var record = AIChatToolRecord(tool: .undoSettings, state: .running, sharing: .withheld)
        let reply = AIChatMessage(sequence: question.sequence + 1, role: .assistant, content: "", state: .generating, toolRecords: [record])
        let request = AIChatGeneration(conversationID: chat.id, messageID: reply.id, usesTools: true)
        request.replySource = .localUndo
        chat.generation = request
        recordTurn(in: chat, question: question, reply: reply, replacing: false, preserveDraft: true)
        request.setPetPhase(.executing, in: chat)
        request.task = Task { [weak self] in
            guard let self else { return }
            await writes.flush()
            guard request.matches(chat) else { return }
            do {
                guard writes.error == nil else { throw AIChatError.historyUnavailable }
                let plan = try configuration.plan(action, question: question.content, chat: chat)
                guard plan.undoID == recordID else { throw AIChatToolError.staleTarget }
                let result = try await configuration.apply(plan, action: action, chat: chat, recordID: record.id) {
                    try Task.checkCancellation()
                    guard request.matches(chat) else { throw CancellationError() }
                }
                guard request.matches(chat) else { return }
                record.state = result.failed ? .failed : .completed
                record.summary = TerminalAISecretRedactor.redact(result.summary)
                if let detail = result.detail { chat.localResults[record.id] = TerminalAISecretRedactor.redact(detail) }
            } catch {
                guard request.matches(chat) else { return }
                record.state = .failed
                record.summary = (error as? AIChatToolError)?.localizedDescription ?? (error as? AIChatError)?.localizedDescription
                    ?? AIChatToolError.executionFailed.localizedDescription
            }
            chat.messages[chat.messages.count - 1].toolRecords = [record]
            chat.messages[chat.messages.count - 1].content = record.summary ?? ""
            finish(chat, request: request, state: record.state == .completed ? .complete : .failed)
        }
    }

    /// A one-time choice of the local vault must never opt this conversation into
    /// model tools or fall through to a provider when the question is ambiguous.
    func lookupLocally(_ chat: AIChatSession, question: String, unlockID: UUID?, requiresAssistant: Bool = false) {
        guard selected === chat, chat.generation == nil, !chat.info.isGenerating, !chat.needsPage,
              writes.error == nil, chat.info.draft == question, !requiresAssistant || chat.assistantEnabled else { return }
        guard let site = BitwardenChatLookup.directSite(in: question) else {
            chat.bitwardenLookup = BitwardenChatLookup()
            return
        }
        let message = AIChatMessage(sequence: chat.info.messageCount + 1, role: .user, content: question)
        let record = AIChatToolRecord(tool: .openBitwarden, state: .completed)
        let reply = AIChatMessage(sequence: message.sequence + 1, role: .assistant, content: "", toolRecords: [record])
        let lookup = BitwardenChatLookup(query: site, recordID: record.id, unlockID: unlockID,
                                         requiresAssistant: requiresAssistant)
        recordTurn(in: chat, question: message, reply: reply, replacing: false, lookup: lookup)
    }

    private func startReply(in chat: AIChatSession, question: AIChatMessage, replacing: Bool,
                            bitwardenUnlockID: UUID? = nil, localVaultAvailable: Bool = false) {
        guard selected === chat, chat.generation == nil, !chat.info.isGenerating, !chat.needsPage,
              writes.error == nil else { return }
        // Handle a current, explicit lookup before constructing a provider. The live
        // card owns the search. Only the question and a status record are persisted.
        if !replacing, localVaultAvailable || bitwardenUnlockID != nil, chat.directBitwardenSite != nil {
            lookupLocally(chat, question: question.content, unlockID: bitwardenUnlockID, requiresAssistant: true)
            return
        }
        guard let service, let model = model(for: chat), service.isAvailable(model) else {
            chat.inputError = AIChatError.unavailableModel.localizedDescription
            return
        }
        let reply = AIChatMessage(sequence: question.sequence + 1, role: .assistant, content: "", model: model.name,
                                  provider: model.providerName, state: .generating,
                                  toolRecords: replacing ? chat.messages.last?.toolRecords : nil)
        let executor = chat.assistantEnabled ? toolExecutor : nil
        let request = AIChatGeneration(conversationID: chat.id, messageID: reply.id, usesTools: executor != nil)
        let run = executor.map {
            AIChatToolRun(chat: chat, request: request, model: model, tools: chat.availableTools, executor: $0)
        }
        let builder: AIChatContextBuilder
        let provider: any TerminalAIProvider
        do {
            let hints = run == nil ? nil : configuration?.schemaHints(for: question.content)
            builder = try AIChatContextBuilder(question: question.content, window: model.contextWindow, tools: run?.tools ?? [], hints: hints)
            provider = try providerFactory?(model) ?? service.provider(for: model) { [weak chat, weak request] resolved in
                // A service can resolve a model alias to a versioned ID. Keep the user's selection for the next turn.
                guard let chat, let request, request.matches(chat) else { return }
                chat.messages[chat.messages.count - 1].model = resolved
            }
        } catch {
            chat.inputError = AIChatService.errorMessage(error, for: model)
            return
        }
        chat.generation = request
        chat.info.model = model
        recordTurn(in: chat, question: question, reply: reply, replacing: replacing)
        PetTaskSources.shared.aiChanged(chat)

        // This unstructured task belongs to the conversation, not the lifetime of the SwiftUI page.
        request.task = Task { [weak self, weak chat] in
            guard let self, let chat else { return }
            do {
                await writes.flush()
                try Task.checkCancellation()
                guard writes.error == nil else { throw AIChatError.historyUnavailable }
                let context = try await database.context(in: chat.id, before: question, builder: builder)
                guard request.matches(chat), !Task.isCancelled else { return }
                if context.trimmed { chat.messages[chat.messages.count - 1].historyTrimmed = true }
                if let run {
                    guard let provider = provider as? any AIChatToolProvider else { throw AIChatToolError.unsupported }
                    try await streamWithTools(run, context: context, provider: provider)
                } else {
                    for try await fragment in provider.stream(messages: context.messages) {
                        guard request.matches(chat), !Task.isCancelled else { return }
                        receive(fragment, in: chat, request: request)
                    }
                }
                guard request.matches(chat) else { return }
                presentPending(in: chat, request: request)
                // A text-only retry can still display records from an earlier attempt.
                let previousCalls = reply.toolRecords?.count ?? 0
                let last = chat.messages.last
                let localAnswer = last?.toolRecords?.dropFirst(previousCalls).contains {
                    $0.tool == .openBitwarden && $0.state == .completed
                } == true
                guard localAnswer || last?.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                else { throw TerminalAIError.invalidResponse }
                if (run != nil || previousCalls > 0), (chat.messages.last?.toolRecords?.count ?? 0) == previousCalls {
                    chat.messages[chat.messages.count - 1].answeredWithoutTools = true
                }
                finish(chat, request: request, state: .complete)
            } catch {
                guard request.matches(chat) else { return }
                if error is CancellationError {
                    finish(chat, request: request, state: .stopped)
                    return
                }
                if let run { showLocalResults(run, excluding: reply.toolRecords ?? []) }
                finish(chat, request: request, state: .failed, error: AIChatService.errorMessage(error, for: model))
            }
        }
    }

    private func recordTurn(in chat: AIChatSession, question: AIChatMessage, reply: AIChatMessage,
                            replacing: Bool, lookup: BitwardenChatLookup? = nil, preserveDraft: Bool = false) {
        chat.inputError = nil
        if replacing {
            chat.messages.removeLast()
        } else {
            if chat.info.messageCount == 0 && !chat.info.isRenamed {
                chat.info.title = AIChatConversation.title(from: question.content)
            }
            if !preserveDraft { chat.info.draft = "" }
            chat.messages.append(question)
        }
        chat.messages.append(reply)
        chat.bitwardenLookup = lookup
        chat.info.messageCount = reply.sequence
        chat.info.isGenerating = reply.state == .generating
        chat.info.updatedAt = Date()
        chat.info.preview = AIChatConversation.preview(from: question.content)
        save(chat, changes: replacing ? [reply] : [question, reply])
        historyRevision += 1
    }

    func receive(_ fragment: String, in chat: AIChatSession, request: AIChatGeneration) {
        guard !fragment.isEmpty else { return }
        if request.petPhase != .writing { request.setPetPhase(.writing, in: chat) }
        request.pending += fragment
        if chat.messages.last?.content.isEmpty == true {
            presentPending(in: chat, request: request)
        } else if request.displayTask == nil {
            request.displayTask = Task { [weak self, weak chat] in
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                guard let chat, request.matches(chat) else { return }
                self?.presentPending(in: chat, request: request)
            }
        }
    }

    func presentPending(in chat: AIChatSession, request: AIChatGeneration) {
        request.displayTask?.cancel()
        request.displayTask = nil
        guard !request.pending.isEmpty else { return }
        let index = chat.messages.count - 1
        chat.messages[index].content += request.pending
        request.pending = ""
        if request.checkpoint == nil {
            request.checkpoint = Task { [weak self, weak chat] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let chat, request.matches(chat), let message = chat.messages.last else { return }
                request.checkpoint = nil
                self?.save(chat, changes: [message])
            }
        }
    }

    func stop(_ chat: AIChatSession, state: AIChatMessage.State = .stopped) {
        guard let request = chat.generation else { return }
        request.task?.cancel()
        finish(chat, request: request, state: state)
    }

    func finish(_ chat: AIChatSession, request: AIChatGeneration, state: AIChatMessage.State, error: String? = nil) {
        guard request.matches(chat) else { return }
        presentPending(in: chat, request: request)
        request.checkpoint?.cancel()
        chat.approval?.finish(.cancel)
        chat.approval = nil
        chat.generation = nil
        let index = chat.messages.count - 1
        chat.messages[index].interruptTools()
        chat.messages[index].state = state
        chat.messages[index].error = error
        chat.info.isGenerating = false
        chat.info.updatedAt = Date()
        let reply = chat.messages[index]
        if !reply.content.isEmpty { chat.info.preview = AIChatConversation.preview(from: reply.content) }
        save(chat, changes: [reply])
        historyRevision += 1
        if request.replyNotification(for: reply, state: state) == .modelReply {
            notifyReplyReady(in: chat, sink: .shared)
        }
        if selected !== chat { chat.messages = [] }
    }
}
