import Foundation
import Observation

@MainActor @Observable
final class AIChatSession: Identifiable {
    let id: UUID
    var info: AIChatConversation
    var messages: [AIChatMessage] = []
    var pageRequest: UUID?
    struct Jump: Equatable {
        let id = UUID()
        let sequence: Int
    }
    var pendingJump: Jump?
    var isLoading: Bool { pageRequest != nil }
    var loadError: String?
    var inputError: String?
    // Local selections and reversible changes are never persisted as model context.
    var configUndo: AIConfigUndo?
    var configTargets: [String: UUID] = [:]
    var localResults: [UUID: String] = [:]
    var assistantEnabled = true {
        didSet { inputError = nil }
    }
    var availableTools: [AIChatTool] {
        assistantEnabled ? AIChatTool.allCases.filter(FeatureCapabilityRegistry.allows) : []
    }
    var toolsLocked: Bool { info.isGenerating && generation?.usesTools == true }
    var approval: AIChatApproval?
    var files: [UUID: URL] = [:]
    // A single live card, never restored from a tool record or added to model context.
    var bitwardenLookup: BitwardenChatLookup?
    @ObservationIgnored var generation: AIChatGeneration? {
        didSet { if generation == nil { PetTaskSources.shared.aiChanged(self) } }
    }
    @ObservationIgnored var draftSave: Task<Void, Never>?

    init(_ info: AIChatConversation) {
        id = info.id
        self.info = info
    }

    var needsPage: Bool { info.messageCount > 0 && messages.isEmpty }
    var hasOlder: Bool { (messages.first?.sequence ?? 1) > 1 }
}

/// All metadata updates, checkpoints, selections and deletes are ordered at the point of the UI action.
/// If the disk is unavailable retain the unsaved suffix for an explicit retry.
@MainActor @Observable
final class AIChatWriteQueue {
    typealias Operation = (AIChatPersistence) async throws -> Void
    private let database: AIChatPersistence
    @ObservationIgnored private var pending: [Operation] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    private(set) var error: String?

    init(_ database: AIChatPersistence) { self.database = database }

    func append(_ operation: @escaping Operation) {
        pending.append(operation)
        if error == nil { resume() }
    }

    func resume() {
        guard worker == nil, !pending.isEmpty else { return }
        error = nil
        worker = Task {
            defer { worker = nil }
            while let operation = pending.first {
                do {
                    try await operation(database)
                    pending.removeFirst()
                } catch {
                    self.error = "对话尚未保存。\(error.localizedDescription)"
                    return
                }
            }
        }
    }

    func flush() async { await worker?.value }
}

@MainActor @Observable
final class AIChatStore {
    typealias ProviderFactory = (AIChatModel) throws -> any TerminalAIProvider
    let database: AIChatPersistence
    let writes: AIChatWriteQueue
    let providerFactory: ProviderFactory?
    var configuration: AIChatConfiguration?
    var toolExecutor: (any AIChatToolExecuting)?
    var toolTimeout: Duration = .seconds(60)
    var approvalTimeout: Duration = .seconds(300)
    private(set) var service: AIChatService?
    private(set) var sessions: [AIChatSession] = []
    private(set) var selected: AIChatSession?
    private(set) var starting = false
    private(set) var startError: String?
    var notice: String?
    var historyRevision = 0

    init(database: AIChatPersistence = AIChatPersistence(), providerFactory: ProviderFactory? = nil) {
        self.database = database
        writes = AIChatWriteQueue(database)
        self.providerFactory = providerFactory
    }

    func start(settings: TerminalAISettings) async {
        guard selected == nil, !starting else { return }
        starting = true
        startError = nil
        defer { starting = false }
        service = AIChatService(settings: settings)
        settings.chatPermissions.onRevoke = { [weak self] destination in
            guard let self else { return }
            for chat in self.sessions where chat.generation?.usesTools == true {
                if let destination, chat.info.model.map(AIChatPermissions.Destination.init) != destination { continue }
                self.stop(chat)
            }
        }
        settings.chatPermissions.onChoice = { [weak self] in self?.resumePermissionChoices() }
        do {
            let restored = try await database.restore()
            notice = await database.recoveryWarning
            sessions = restored.conversations.map(AIChatSession.init)
            if let chat = sessions.first(where: { $0.id == restored.selectedID }) ?? sessions.first {
                selected = chat
                await loadPage(in: chat)
            } else {
                newChat()
            }
        } catch { startError = error.localizedDescription }
    }

    var sortedSessions: [AIChatSession] {
        sessions.sorted { left, right in
            if left.info.isPinned != right.info.isPinned { return left.info.isPinned }
            return left.info.updatedAt > right.info.updatedAt
        }
    }

    func newChat(model: AIChatModel? = nil) {
        guard let service else { return }
        if let empty = sessions.first(where: { $0.info.isBlank }) {
            empty.bitwardenLookup = nil
            empty.assistantEnabled = true
            empty.info.model = model ?? service.activeModel
            save(empty)
            select(empty)
            return
        }
        let chat = AIChatSession(AIChatConversation(model: model ?? service.activeModel))
        sessions.append(chat)
        historyRevision += 1
        save(chat)
        select(chat)
    }

    func select(_ chat: AIChatSession) {
        guard selected !== chat, sessions.contains(where: { $0 === chat }) else { return }
        if let old = selected {
            old.bitwardenLookup = nil
            old.localResults.removeAll()
            flushDraft(in: old)
            old.pageRequest = nil
            old.pendingJump = nil
            if !old.info.isGenerating { old.messages = [] }
        }
        selected = chat
        writes.append { try await $0.select(chat.id) }
        if chat.needsPage { Task { await self.loadPage(in: chat) } }
    }

    func openSearchHit(_ chat: AIChatSession, sequence: Int?) {
        guard sessions.contains(where: { $0 === chat }) else { return }
        select(chat)
        chat.pendingJump = sequence.flatMap { $0 > 0 && $0 <= chat.info.messageCount ? .init(sequence: $0) : nil }
    }

    /// Extend the same contiguous transcript, retaining in-flight replies, edits and unsaved drafts.
    func resolveJump(_ jump: AIChatSession.Jump, in chat: AIChatSession) async -> UUID? {
        while !Task.isCancelled && selected === chat && chat.pendingJump == jump {
            if let found = chat.messages.first(where: { $0.sequence == jump.sequence }) { return found.id }
            if chat.isLoading {
                do { try await Task.sleep(for: .milliseconds(15)) } catch { return nil }
                continue
            }
            guard chat.needsPage || chat.hasOlder, chat.loadError == nil else { return nil }
            let start = chat.messages.first?.id
            await loadPage(in: chat, limit: 200)
            if start == chat.messages.first?.id { return nil }
        }
        return nil
    }

    func loadPage(in chat: AIChatSession, limit: Int = 50) async {
        guard selected === chat, !chat.isLoading, chat.needsPage || chat.hasOlder else { return }
        let request = UUID()
        chat.pageRequest = request
        chat.loadError = nil
        defer { if chat.pageRequest == request { chat.pageRequest = nil } }
        let before = chat.messages.first?.sequence
        await writes.flush()
        do {
            let page = try await database.messages(in: chat.id, before: before, limit: limit)
            guard chat.pageRequest == request, selected === chat, chat.messages.first?.sequence == before else { return }
            guard writes.error == nil, page.last?.sequence == (before.map { $0 - 1 } ?? chat.info.messageCount)
            else { throw AIChatError.historyUnavailable }
            chat.messages.insert(contentsOf: page, at: 0)
        } catch { if chat.pageRequest == request { chat.loadError = error.localizedDescription } }
    }

    func updateDraft(_ text: String, in chat: AIChatSession) {
        guard selected === chat, chat.info.draft != text else { return }
        let wasBlank = chat.info.isBlank
        chat.info.draft = text
        if wasBlank != chat.info.isBlank { historyRevision += 1 }
        chat.inputError = nil
        chat.draftSave?.cancel()
        chat.draftSave = Task { [weak self, weak chat] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let chat else { return }
            self?.save(chat)
        }
    }

    func flushDraft(in chat: AIChatSession) {
        if chat.draftSave != nil { save(chat) }
    }

    func rename(_ chat: AIChatSession, to title: String) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        chat.info.title = name
        chat.info.isRenamed = true
        save(chat)
        historyRevision += 1
    }

    func togglePin(_ chat: AIChatSession) {
        chat.info.isPinned.toggle()
        save(chat)
        historyRevision += 1
    }

    func delete(_ chat: AIChatSession) {
        guard sessions.contains(where: { $0 === chat }) else { return }
        let rows = sortedSessions.filter { !$0.info.isBlank || $0 === chat }
        chat.draftSave?.cancel()
        chat.draftSave = nil
        chat.generation?.task?.cancel()
        chat.approval?.finish(.cancel)
        chat.approval = nil
        chat.bitwardenLookup = nil
        chat.files.removeAll()
        chat.configUndo = nil
        chat.localResults.removeAll()
        chat.configTargets.removeAll()
        chat.generation?.displayTask?.cancel()
        chat.generation?.checkpoint?.cancel()
        chat.generation = nil
        sessions.removeAll { $0 === chat }
        historyRevision += 1
        writes.append { try await $0.delete(chat.id) }
        if selected === chat {
            selected = nil
            if rows.count > 1, let index = rows.firstIndex(where: { $0 === chat }) {
                select(rows[index + 1 < rows.count ? index + 1 : index - 1])
            } else {
                newChat()
            }
        }
    }

    func model(for chat: AIChatSession) -> AIChatModel? {
        if let saved = chat.info.model { return saved }
        return chat.info.messageCount == 0 ? service?.activeModel : nil
    }

    enum ModelChange: Equatable { case applied, needsConfirmation, unavailable }

    @discardableResult
    func choose(_ model: AIChatModel, in chat: AIChatSession, sharingHistory: Bool = false) -> ModelChange {
        guard selected === chat, !chat.toolsLocked, service?.isAvailable(model) == true else { return .unavailable }
        if chat.info.messageCount > 0 && !sharingHistory && chat.info.model?.sharesDestination(with: model) != true {
            return .needsConfirmation
        }
        chat.info.model = model
        chat.inputError = nil
        save(chat)
        return .applied
    }

    func save(_ chat: AIChatSession, changes: [AIChatMessage] = []) {
        guard sessions.contains(where: { $0 === chat }) else { return }
        chat.draftSave?.cancel()
        chat.draftSave = nil
        let info = chat.info
        writes.append { try await $0.save(info, messages: changes) }
    }

    func search(_ text: String) async throws -> Set<UUID> {
        await writes.flush()
        try Task.checkCancellation()
        return try await database.search(text)
    }

    func searchHistory(_ text: String) async throws -> [UUID: AIChatSearchMatch] {
        await writes.flush()
        try Task.checkCancellation()
        guard writes.error == nil else { throw AIChatError.historyUnavailable }
        return try await database.searchHistory(text)
    }

    func transcript(_ chat: AIChatSession) async throws -> String {
        if chat.info.isGenerating, let message = chat.messages.last { save(chat, changes: [message]) }
        await writes.flush()
        guard writes.error == nil else { throw AIChatError.historyUnavailable }
        return try await database.exportMarkdown(chat.id)
    }

    func flush() async {
        if let selected { flushDraft(in: selected) }
        await writes.flush()
    }

    func prepareForTermination() async {
        for chat in sessions where chat.info.isGenerating { stop(chat, state: .interrupted) }
        writes.resume()
        await flush()
        if writes.error == nil { await database.close() }
    }
}
