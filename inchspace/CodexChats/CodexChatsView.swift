import AppKit
import SwiftUI

struct CodexChatsView: WorkspacePage {
    var onCounts: ((Int, Int) -> Void)?
    private enum Scope: String, CaseIterable {
        case all = "全部", current = "未归档", archived = "已归档"
    }

    @State private var chats: [CodexChat] = []
    @State private var service: CodexChatService?
    @SceneStorage("codexChats.scope") private var scope = Scope.all
    @SceneStorage("codexChats.search") private var query = ""
    @SceneSelection<UUID>("codexChats.selection") private var selection
    @StateObject private var batch = AppBatchOperation<UUID>()
    @FocusState private var tableFocused: Bool
    @SceneStorage("codexChats.inspector") private var showsInspector = false
    @SceneStorage("codexChats.columns") private var columns = TableColumnCustomization<CodexChat>()
    @State private var sortOrder = [KeyPathComparator(\CodexChat.updatedAt, order: .reverse)]
    @State private var searchRequest = 0

    private var selected: CodexChat? { selection.count == 1 ? filtered.first { selection.contains($0.id) } : nil }
    private var selectedChats: [CodexChat] { filtered.sorted(using: sortOrder).filter { selection.contains($0.id) } }
    private var processing: Bool { busy || batch.running }
    private func rescan() { Task { await refresh() } }

    @State private var busy = false
    @State private var pending: [CodexChat] = []
    @State private var errorMessage: String?
    @State private var lastDeletedCount = 0

    private var filtered: [CodexChat] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return chats.filter { (scope == .all || $0.isArchived == (scope == .archived)) && $0.matches(search) }
    }

    var pageContent: some View {
        AppPage(.browser) {
            VStack(spacing: 0) {
                if let errorMessage { AppBanner(errorMessage, severity: .error, retry: rescan) }
                HStack(spacing: AppTokens.rowGap) {
                    LocalToolSearchField(prompt: "搜索标题、工作目录或对话 ID", text: $query, focusRequest: searchRequest)
                    Picker("归档状态", selection: $scope) {
                        ForEach(Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.menu)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(AppTokens.rowGap)
                Divider()
                chatTable
                Divider()
                AppBatchFeedback(operation: batch, resultText: { result in
                    result.replacingOccurrences(of: "删除对话 · 成功 \(lastDeletedCount)", with: "已删除 \(lastDeletedCount) 个对话")
                })
                if !selection.isEmpty {
                    AppBatchBar(count: selection.count, clear: { selection.removeAll() }) { actions(selectedChats) }
                } else {
                    Text("显示 \(filtered.count) / 共 \(chats.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(AppTokens.rowGap)
                }
            }
        }
        .appInspector(isPresented: $showsInspector, storageKey: "codexChats.inspectorWidth", selectionKey: selection) {
            if let selected {
                Form {
                    Section("对话") {
                        Text(selected.title).font(.headline)
                        LabeledContent("归档状态", value: selected.isArchived ? "已归档" : "未归档")
                        LabeledContent("最近更新", value: Date(timeIntervalSince1970: selected.updatedAt).formatted())
                    }
                    Section("工作目录") { Text(selected.cwd).font(.callout.monospaced()); Button("在访达中显示") { reveal([selected]) } }
                    Section("对话 ID") { Text(selected.id.uuidString.lowercased()).font(.callout.monospaced()) }
                }.formStyle(.grouped).textSelection(.enabled)
            } else if selection.count > 1 {
                Form { Section("已选 \(selection.count) 个对话") { LabeledContent("已归档", value: "\(selectedChats.filter(\.isArchived).count)"); actions(selectedChats) } }.formStyle(.grouped)
            } else {
                AppEmptyState("请选择对话", symbol: "bubble.left.and.bubble.right", description: "从表格中选择对话以查看详情。")
            }
        }
        .appWindowToolbar(.codexChats, subtitle: "共 \(chats.count) 个对话") {
            if busy { ProgressView("正在读取对话").controlSize(.small) }
            Button("检查器", systemImage: "sidebar.right") { showsInspector.toggle() }.help("显示或隐藏对话详情")
            Menu("更多操作", systemImage: "ellipsis") {
                actions(selectedChats)
            }.help("更多对话操作")
            Button("重新扫描", systemImage: "arrow.clockwise", action: rescan).appPrimaryToolbarAction().disabled(processing)
                .help(busy ? "正在处理对话，请稍候" : "重新读取本机对话")
        }
        .appCommands {
            if !processing { AppCommand("重新扫描", key: "r", action: rescan) }
            AppCommand("搜索对话", key: "f", action: { searchRequest += 1 })
            AppCommand("显示或隐藏检查器", key: "i", modifiers: [.command, .option], action: { showsInspector.toggle() })
            if !selectedChats.isEmpty, !processing {
                AppCommand("删除所选 \(selection.count) 个对话…") { pending = selectedChats }
                AppCommand("在访达中显示 \(selection.count) 个对话的工作目录") { reveal(selectedChats) }
                AppCommand("复制 \(selection.count) 个对话 ID") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(copiedIDs(selectedChats), forType: .string) }
            }
        }
        .task { await refresh() }
        .alert("永久删除 \(pending.count) 个对话？", isPresented: Binding(get: { !pending.isEmpty }, set: { if !$0 { pending = [] } }), presenting: pending) { chats in
            Button("永久删除", role: .destructive) { delete(chats) }
            Button("取消", role: .cancel) { }
        } message: { chats in
            Text(AppBatchConfirmation.message(names: chats.map(\.title), consequence: "将永久删除本机 Codex 对话及其历史记录，无法撤销。"))
        }
    }

    private var chatTable: some View {
        let rows = filtered.sorted(using: sortOrder)
        return Table(rows, selection: $selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("对话", value: \.title) { chat in
                HStack(spacing: 4) {
                    if chat.isArchived { Image(systemName: "archivebox").foregroundStyle(.secondary).accessibilityLabel("已归档") }
                    Text(chat.title).lineLimit(1)
                }.help("\(chat.title)\n\(chat.id.uuidString.lowercased())")
            }.width(min: 145, ideal: 260).customizationID("title")
            TableColumn("工作目录", value: \.cwd) { chat in
                Text((chat.cwd as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(chat.cwd)
            }.width(min: 105, ideal: 180).customizationID("cwd")
            TableColumn("最近更新", value: \.updatedAt) { chat in
                AppTableDate(date: Date(timeIntervalSince1970: chat.updatedAt))
            }.width(min: 112, ideal: 140).customizationID("updatedAt")
        }
        .appTable()
        .focused($tableFocused)
        .appSelection($selection, visible: rows.map(\.id), ready: service != nil)
        .contextMenu(forSelectionType: UUID.self) { ids in
            if ids.isEmpty { Button("全选可见对话") { selection = Set(rows.map(\.id)) }; Button("重新扫描", action: rescan) }
            else {
                if ids.count == 1 { Button("查看详情") { selection = ids; showsInspector = true } }
                actions(rows.filter { ids.contains($0.id) })
            }
        } primaryAction: { ids in reveal(rows.filter { ids.contains($0.id) }) }
        .onDeleteCommand { if !processing { pending = selectedChats } }
        .overlay {
            if rows.isEmpty {
                if busy { ProgressView("正在读取对话…") }
                else if !query.isEmpty || scope != .all {
                    AppEmptyState("没有匹配的对话", symbol: "magnifyingglass", description: "更改关键词或归档状态。", actionTitle: "清除筛选") {
                        query = ""
                        scope = .all
                    }
                } else { AppEmptyState("没有对话", symbol: "bubble.left.and.bubble.right", description: "尚未找到本机的 Codex 对话。", actionTitle: "重新扫描", action: rescan) }
            }
        }
    }

    private func copiedIDs(_ chats: [CodexChat]) -> String { chats.map { $0.id.uuidString.lowercased() }.joined(separator: "\n") }

    @ViewBuilder private func actions(_ chats: [CodexChat]) -> some View {
        Button("在访达中显示工作目录", systemImage: "folder") { reveal(chats) }.disabled(chats.isEmpty)
        AppCopyButton("复制对话 ID", text: { copiedIDs(chats) }).disabled(chats.isEmpty)
        Button("删除 \(chats.count) 个对话…", role: .destructive) { pending = chats }.disabled(chats.isEmpty || processing)
    }

    private func reveal(_ chats: [CodexChat]) {
        let paths = Set(chats.map(\.cwd))
        let existing = paths.filter { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) }
        if !existing.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(existing.sorted().map { URL(fileURLWithPath: $0) }) }
        errorMessage = existing.count == paths.count ? nil : "有 \(paths.count - existing.count) 个工作目录已移动或删除。"
    }

    private func refresh() async {
        guard !processing else { return }
        busy = true
        defer { busy = false }
        do {
            let source = try CodexChatService.installed()
            chats = try await source.list()
            onCounts?(chats.count, chats.filter(\.isArchived).count)
            service = source
            errorMessage = nil
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func delete(_ items: [CodexChat]) {
        guard !processing, let service else { return }
        let titles = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.title) })
        batch.run(ids: items.map(\.id), title: "删除对话", operation: { id in
            do { try await service.delete(id: id) }
            catch { throw SystemToolError(message: "\(titles[id] ?? "对话")（\(id.uuidString.lowercased())）· \(error.localizedDescription)") }
        }, completion: { removed in
            chats.removeAll { removed.contains($0.id) }
            onCounts?(chats.count, chats.filter(\.isArchived).count)
            selection.subtract(removed)
            lastDeletedCount = removed.count
            tableFocused = true
        })
    }
}
