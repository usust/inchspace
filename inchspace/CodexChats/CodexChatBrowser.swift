import Foundation
import Observation

/// Paths come from the thread list. Do not resolve file URLs or fold Unicode spellings.
struct CodexChatDirectory: Hashable {
    let bytes: Data
    init(_ path: String) { bytes = Data(path.utf8) }
    var path: String { String(decoding: bytes, as: UTF8.self) }

    var label: String {
        guard !bytes.isEmpty else { return "未记录目录" }
        let value = path
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines) != value || value.rangeOfCharacter(from: .controlCharacters) != nil
            ? value.debugDescription : value
        // Two visually identical paths can be distinct on the source filesystem.
        return value.precomposedStringWithCanonicalMapping.utf8.elementsEqual(bytes) ? name : "\(name)（\(bytes.count) 字节）"
    }

    struct Summary: Identifiable {
        let id: CodexChatDirectory
        var archived = 0
        var current = 0
        var updatedAt: TimeInterval
    }

    static func summaries(_ chats: [CodexChat]) -> [Summary] {
        var groups: [Self: Summary] = [:]
        for chat in chats {
            let key = Self(chat.cwd)
            var group = groups[key] ?? Summary(id: key, updatedAt: chat.updatedAt)
            if chat.isArchived { group.archived += 1 } else { group.current += 1 }
            group.updatedAt = max(group.updatedAt, chat.updatedAt)
            groups[key] = group
        }
        return groups.values.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.bytes.lexicographicallyPrecedes($1.id.bytes)
        }
    }
}

@MainActor @Observable final class CodexChatBrowser {
    enum Scope: String, CaseIterable { case all = "全部", current = "未归档", archived = "已归档" }

    struct Filter: Equatable {
        var directory: CodexChatDirectory?
        var scope: Scope = .all
        var query = ""

        func apply(to chats: [CodexChat]) -> [CodexChat] {
            let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return chats.filter { chat in
                if let directory, !chat.cwd.utf8.elementsEqual(directory.bytes) { return false }
                return (scope == .all || chat.isArchived == (scope == .archived)) && chat.matches(search)
            }
        }
    }

    struct Source {
        let chats: [CodexChat]
        let delete: @MainActor (UUID) async throws -> Void

        static func load() async throws -> Self {
            let service = try CodexChatService.installed()
            let chats = try await service.list()
            return Self(chats: chats, delete: { try await service.delete(id: $0) })
        }
    }

    /// Capture the whole intended selection, including IDs that might already be stale.
    struct Request: Identifiable {
        let id = UUID()
        let revision: UUID
        let ids: Set<UUID>
        let items: [CodexChat]
        let requiresSelection: Bool

        init(revision: UUID, ids: Set<UUID>, rows: [CodexChat], requiresSelection: Bool = false) {
            self.revision = revision
            self.ids = ids
            items = ids.isEmpty ? [] : rows.filter { ids.contains($0.id) }
            self.requiresSelection = requiresSelection
        }

        var message: String {
            AppBatchConfirmation.message(names: items.map { "\($0.title)（\($0.id.uuidString.prefix(8).lowercased())）" },
                                         consequence: "将永久删除本机 Codex 对话及其历史记录，无法撤销。")
        }
    }

    private(set) var chats: [CodexChat] = []
    private(set) var visible: [CodexChat] = []
    private(set) var filter = Filter()
    private(set) var revision = UUID()
    private(set) var loading = false
    private(set) var deleting = false
    private(set) var lastDeletedCount = 0
    private(set) var pending: Request?
    private var remove: (@MainActor (UUID) async throws -> Void)?
    let batch = AppBatchOperation<UUID>()
    var selection = Set<UUID>()
    var showsDirectories = false
    var errorMessage: String?
    var ready: Bool { remove != nil }
    var processing: Bool { loading || deleting }
    var canInteract: Bool { !processing && !showsDirectories && pending == nil }

    func updateFilter(_ edit: (inout Filter) -> Void) {
        guard !processing else { return }
        var next = filter
        edit(&next)
        guard filter != next else { return }
        filter = next
        pending = nil
        selection = []
        batch.dismiss()
        rebuild()
    }

    func refresh(using load: () async throws -> Source) async {
        guard !processing, !showsDirectories else { return }
        loading = true
        pending = nil
        batch.dismiss()
        revision = UUID()
        defer { loading = false }
        do {
            let result = try await load()
            try Task.checkCancellation()
            chats = result.chats
            remove = result.delete
            rebuild()
            errorMessage = nil
        } catch is CancellationError { }
        catch {
            remove = nil
            errorMessage = chats.isEmpty ? error.localizedDescription : "刷新失败，当前显示上次载入的对话。删除和访达操作已停用。\n\(error.localizedDescription)"
        }
    }

    private func rebuild() {
        revision = UUID()
        visible = filter.apply(to: chats)
        selection.formIntersection(visible.map(\.id))
    }

    /// Revalidate action callbacks from menus and from a fading inspector before any side effect.
    func matches(_ request: Request) -> Bool {
        guard !processing, !showsDirectories, request.revision == revision, !request.ids.isEmpty,
              request.items.count == request.ids.count,
              !request.requiresSelection || request.ids == selection else { return false }
        let current = Dictionary(uniqueKeysWithValues: visible.filter { request.ids.contains($0.id) }.map { ($0.id, $0) })
        return current.count == request.ids.count && request.items.allSatisfy { item in
            guard let chat = current[item.id] else { return false }
            return chat.updatedAt == item.updatedAt && chat.isArchived == item.isArchived
                && chat.cwd.utf8.elementsEqual(item.cwd.utf8) && chat.title.utf8.elementsEqual(item.title.utf8)
        }
    }

    func copiedIDs(_ request: Request) -> String {
        guard pending == nil, matches(request) else { return "" }
        return request.items.map { $0.id.uuidString.lowercased() }.joined(separator: "\n")
    }

    func reveal(_ request: Request, exists: (String) -> Bool, show: ([String]) -> Void) {
        guard ready, pending == nil, matches(request) else { return }
        let paths = Set(request.items.map { CodexChatDirectory($0.cwd) })
        let existing = paths.map(\.path).filter { !$0.isEmpty && exists($0) }
        if !existing.isEmpty { show(existing.sorted()) }
        errorMessage = existing.count == paths.count ? nil : "有 \(paths.count - existing.count) 个工作目录未记录、已移动或删除。"
    }

    func requestDeletion(_ request: Request) {
        guard ready, pending == nil, matches(request) else { return }
        // Each presentation has a fresh identity, even if a cancelled retry is reopened.
        pending = Request(revision: revision, ids: request.ids, rows: request.items, requiresSelection: request.requiresSelection)
    }

    func cancelDeletion(_ request: Request) {
        if pending?.id == request.id { pending = nil }
    }

    func confirmDeletion(_ request: Request, completion: @escaping () -> Void = {}) {
        guard pending?.id == request.id else { return }
        pending = nil
        guard let remove, matches(request) else {
            errorMessage = "对话或筛选范围已变化，请重新选择后确认。"
            return
        }
        deleting = true
        let titles = Dictionary(uniqueKeysWithValues: request.items.map { ($0.id, $0.title) })
        var failed = Set<UUID>()
        batch.run(ids: request.items.map(\.id), title: "删除对话", operation: { id in
            do { try await remove(id) }
            catch {
                failed.insert(id)
                throw SystemToolError(message: "\(titles[id] ?? "对话")（\(id.uuidString.lowercased())）· \(error.localizedDescription)")
            }
        }, completion: { [weak self] removed in
            guard let self else { return }
            chats.removeAll { removed.contains($0.id) }
            rebuild()
            lastDeletedCount = removed.count
            deleting = false
            // The shared batch normally retries the previous operation directly. Deletion needs a new confirmation.
            if !failed.isEmpty {
                let retry = Request(revision: revision, ids: failed, rows: request.items)
                batch.setRetryAction { [weak self] in self?.requestDeletion(retry) }
            }
            completion()
        })
    }
}
