import Foundation

@MainActor
final class AIChatGeneration {
    let requestID = UUID()
    let conversationID: UUID
    let messageID: UUID
    var task: Task<Void, Never>?
    var displayTask: Task<Void, Never>?
    var pending = ""
    var checkpoint: Task<Void, Never>?

    init(conversationID: UUID, messageID: UUID) {
        self.conversationID = conversationID
        self.messageID = messageID
    }

    func matches(_ chat: AIChatSession) -> Bool {
        chat.id == conversationID && chat.generation?.requestID == requestID && chat.messages.last?.id == messageID
    }
}

extension AIChatStore {
    func send(_ chat: AIChatSession) {
        let text = chat.info.draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        startReply(in: chat, question: AIChatMessage(sequence: chat.info.messageCount + 1, role: .user, content: text),
                   replacing: false)
    }

    func regenerate(_ chat: AIChatSession) {
        guard chat.messages.last?.role == .assistant, let user = chat.messages.dropLast().last,
              user.role == .user else { return }
        startReply(in: chat, question: user, replacing: true)
    }

    private func startReply(in chat: AIChatSession, question: AIChatMessage, replacing: Bool) {
        guard selected === chat, chat.generation == nil, !chat.info.isGenerating, !chat.needsPage,
              writes.error == nil, let service else { return }
        guard let model = model(for: chat), service.isAvailable(model) else {
            chat.inputError = AIChatError.unavailableModel.localizedDescription
            return
        }
        let reply = AIChatMessage(sequence: question.sequence + 1, role: .assistant, content: "", model: model.name,
                                  provider: model.providerName, state: .generating,
                                  toolRecords: replacing ? chat.messages.last?.toolRecords : nil)
        let request = AIChatGeneration(conversationID: chat.id, messageID: reply.id)
        let run: AIChatToolRun?
        let builder: AIChatContextBuilder
        let provider: any TerminalAIProvider
        do {
            if chat.mode == .chat { run = nil }
            else {
                guard let toolExecutor, !chat.availableTools.isEmpty else { throw AIChatToolError.unavailable }
                run = AIChatToolRun(chat: chat, request: request, model: model, mode: chat.mode,
                                    tools: chat.availableTools, executor: toolExecutor)
            }
            builder = try AIChatContextBuilder(question: question.content, window: model.contextWindow, tools: run?.tools ?? [])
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
        chat.inputError = nil
        if replacing {
            chat.messages.removeLast()
        } else {
            if chat.info.messageCount == 0 && !chat.info.isRenamed {
                chat.info.title = AIChatConversation.title(from: question.content)
            }
            chat.info.draft = ""
            chat.messages.append(question)
        }
        chat.messages.append(reply)
        chat.info.messageCount = reply.sequence
        chat.info.isGenerating = true
        chat.info.updatedAt = Date()
        chat.info.preview = AIChatConversation.preview(from: question.content)
        save(chat, changes: replacing ? [reply] : [question, reply])
        historyRevision += 1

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
                guard let content = chat.messages.last?.content,
                      !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TerminalAIError.invalidResponse }
                // A text-only retry can still display records from an earlier attempt.
                let previousCalls = reply.toolRecords?.count ?? 0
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
                finish(chat, request: request, state: .failed, error: AIChatService.errorMessage(error, for: model))
            }
        }
    }

    func receive(_ fragment: String, in chat: AIChatSession, request: AIChatGeneration) {
        guard !fragment.isEmpty else { return }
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
        if selected !== chat { chat.messages = [] }
    }
}
