import AppKit
import SwiftUI

struct CodexChatsView: WorkspacePage {
    typealias Request = CodexChatBrowser.Request
    var onCounts: ((Int, Int) -> Void)?
    var load: @MainActor () async throws -> CodexChatBrowser.Source = CodexChatBrowser.Source.load
    @State var browser = CodexChatBrowser()
    @SceneStorage("codexChats.scope") private var savedScope = CodexChatBrowser.Scope.all
    @SceneStorage("codexChats.search") private var savedQuery = ""
    @SceneSelection<UUID>("codexChats.selection") private var savedSelection
    @FocusState private var tableFocused: Bool
    @SceneStorage("codexChats.inspector") private var showsInspector = false
    @SceneStorage("codexChats.columns") private var columns = TableColumnCustomization<CodexChat>()
    @State private var sortOrder = [KeyPathComparator(\CodexChat.updatedAt, order: .reverse)]
    @State private var searchRequest = 0

    var pageContent: some View {
        @Bindable var browser = browser
        let rows = browser.visible.sorted(using: sortOrder)
        let revision = browser.revision
        let selected = Request(revision: revision, ids: browser.selection, rows: rows, requiresSelection: true)
        AppPage(.browser) {
            VStack(spacing: 0) {
                if let error = browser.errorMessage { AppBanner(error, severity: .error, retry: rescan) }
                filters
                Divider()
                chatTable(rows, revision: revision, selected: selected)
                Divider()
                AppBatchFeedback(operation: browser.batch, resultText: { result in
                    result.replacingOccurrences(of: "删除对话 · 成功 \(browser.lastDeletedCount)", with: "已删除 \(browser.lastDeletedCount) 个对话")
                })
                if !selected.items.isEmpty {
                    AppBatchBar(count: selected.items.count, clear: { browser.selection = [] }) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: AppTokens.inlineGap) { actions(selected) }.fixedSize()
                            Menu("所选对话操作") { actions(selected) }.fixedSize()
                        }
                    }.disabled(!browser.canInteract)
                } else {
                    Text("显示 \(rows.count) / 共 \(browser.chats.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(AppTokens.rowGap)
                }
            }
        }
        .appInspector(isPresented: $showsInspector, storageKey: "codexChats.inspectorWidth", selectionKey: browser.selection) {
            inspector(selected)
        }
        .appWindowToolbar(.codexChats, subtitle: "共 \(browser.chats.count) 个对话") {
            if browser.loading { ProgressView("正在读取对话").controlSize(.small) }
            Button("检查器", systemImage: "sidebar.right") { showsInspector.toggle() }.help("显示或隐藏对话详情")
            Menu("更多操作", systemImage: "ellipsis") { actions(selected) }.help("更多对话操作")
            Button("重新扫描", systemImage: "arrow.clockwise", action: rescan).appPrimaryToolbarAction().disabled(!browser.canInteract)
                .help(browser.processing ? "正在处理对话，请稍候" : "重新读取本机对话")
        }
        .appCommands {
            if browser.canInteract {
                AppCommand("重新扫描", key: "r", action: rescan)
                AppCommand("搜索对话", key: "f", action: { searchRequest += 1 })
                if !browser.chats.isEmpty { AppCommand("按工作目录浏览…", action: showDirectories) }
                AppCommand("显示或隐藏检查器", key: "i", modifiers: [.command, .option], action: { showsInspector.toggle() })
                if !selected.items.isEmpty {
                    if browser.ready {
                        AppCommand("删除所选 \(selected.items.count) 个对话…") { browser.requestDeletion(selected) }
                        if selected.items.contains(where: { !$0.cwd.isEmpty }) {
                            AppCommand("在访达中显示 \(selected.items.count) 个对话的工作目录") { reveal(selected) }
                        }
                    }
                    AppCommand("复制 \(selected.items.count) 个对话 ID") {
                        let text = browser.copiedIDs(selected)
                        guard !text.isEmpty else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
            }
        }
        .task {
            browser.updateFilter { $0.query = savedQuery; $0.scope = savedScope }
            browser.selection = savedSelection
            await refresh()
        }
        .onChange(of: browser.filter.query) { savedQuery = browser.filter.query }
        .onChange(of: browser.filter.scope) { savedScope = browser.filter.scope }
        .onChange(of: browser.selection) { savedSelection = browser.selection }
        .preference(key: WorkspaceEditorPresented.self, value: browser.showsDirectories || browser.pending != nil)
        .sheet(isPresented: $browser.showsDirectories) {
            CodexChatDirectoriesView(groups: CodexChatDirectory.summaries(browser.chats), current: browser.filter.directory) { directory in
                guard browser.showsDirectories, browser.revision == revision else { return }
                browser.updateFilter { $0.directory = directory }
                showsInspector = false
            }
        }
        .alert("永久删除 \(browser.pending?.items.count ?? 0) 个对话？", isPresented: Binding(
            get: { browser.pending != nil }, set: { _ in }
        ), presenting: browser.pending) { request in
            Button("永久删除", role: .destructive) {
                browser.confirmDeletion(request) { reportCounts(); tableFocused = true }
            }
            Button("取消", role: .cancel) { browser.cancelDeletion(request) }
        } message: { Text(verbatim: $0.message) }
    }

    private var filters: some View {
        VStack(spacing: AppTokens.inlineGap) {
            HStack(spacing: AppTokens.inlineGap) {
                LocalToolSearchField(prompt: "搜索标题、工作目录或对话 ID", text: Binding(
                    get: { browser.filter.query }, set: { value in browser.updateFilter { $0.query = value } }
                ), focusRequest: searchRequest)
                Picker("归档状态", selection: Binding(
                    get: { browser.filter.scope }, set: { value in browser.updateFilter { $0.scope = value } }
                )) {
                    ForEach(CodexChatBrowser.Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.menu).labelsHidden().fixedSize().help("筛选归档状态")
                Spacer(minLength: 0)
                Button("按工作目录浏览…", systemImage: "folder", action: showDirectories)
                    .disabled(browser.chats.isEmpty).fixedSize().accessibilityIdentifier("codexChats.directories")
            }
            if let directory = browser.filter.directory {
                HStack {
                    Image(systemName: "folder.fill").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(verbatim: directory.label).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).help(directory.label)
                    Spacer(minLength: 0)
                    Button("清除目录", systemImage: "xmark.circle") { browser.updateFilter { $0.directory = nil } }
                        .buttonStyle(.borderless).fixedSize()
                }
            }
        }.padding(AppTokens.rowGap).disabled(!browser.canInteract)
    }

    @ViewBuilder private func inspector(_ request: Request) -> some View {
        if request.items.count == 1, let selected = request.items.first {
            Form {
                Section("对话") {
                    Text(selected.title).font(.headline)
                    LabeledContent("归档状态", value: selected.isArchived ? "已归档" : "未归档")
                    LabeledContent("最近更新", value: Date(timeIntervalSince1970: selected.updatedAt).formatted())
                }
                Section("工作目录") {
                    Text(verbatim: CodexChatDirectory(selected.cwd).label).font(.callout.monospaced())
                    Button("在访达中显示") { reveal(request) }.disabled(selected.cwd.isEmpty || !browser.ready || !browser.canInteract)
                }
                Section("对话 ID") { Text(selected.id.uuidString.lowercased()).font(.callout.monospaced()) }
            }.formStyle(.grouped).textSelection(.enabled)
        } else if request.items.count > 1 {
            Form {
                Section("已选 \(request.items.count) 个对话") {
                    LabeledContent("已归档", value: "\(request.items.filter(\.isArchived).count)")
                    actions(request)
                }
            }.formStyle(.grouped)
        } else {
            AppEmptyState("请选择对话", symbol: "bubble.left.and.bubble.right", description: "从表格中选择对话以查看详情。")
        }
    }

    private func chatTable(_ rows: [CodexChat], revision: UUID, selected: Request) -> some View {
        let selection = Binding(get: { browser.selection }, set: { ids in
            guard browser.revision == revision, browser.canInteract else { return }
            browser.selection = ids.intersection(rows.map(\.id))
        })
        return Table(rows, selection: selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("对话", value: \.title) { chat in
                HStack(spacing: 4) {
                    if chat.isArchived { Image(systemName: "archivebox").foregroundStyle(.secondary).accessibilityLabel("已归档") }
                    Text(chat.title).lineLimit(1)
                }.help("\(chat.title)\n\(chat.id.uuidString.lowercased())")
            }.width(min: 145, ideal: 260).customizationID("title")
            TableColumn("工作目录", value: \.cwd) { chat in
                let label = CodexChatDirectory(chat.cwd).label
                Text(verbatim: (label as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(label)
            }.width(min: 105, ideal: 180).customizationID("cwd")
            TableColumn("最近更新", value: \.updatedAt) { chat in
                AppTableDate(date: Date(timeIntervalSince1970: chat.updatedAt))
            }.width(min: 112, ideal: 140).customizationID("updatedAt")
        }
        .appTable()
        .focused($tableFocused)
        .appSelection(selection, visible: rows.map(\.id), ready: browser.ready, enabled: browser.canInteract)
        .contextMenu(forSelectionType: UUID.self) { ids in
            if ids.isEmpty {
                Button("全选可见对话") { selection.wrappedValue = Set(rows.map(\.id)) }
                Button("重新扫描", action: rescan)
            } else {
                let request = Request(revision: revision, ids: ids, rows: rows)
                if ids.count == 1 {
                    Button("查看详情") {
                        guard browser.canInteract, browser.matches(request) else { return }
                        selection.wrappedValue = ids
                        showsInspector = true
                    }
                }
                actions(request)
            }
        } primaryAction: { ids in reveal(Request(revision: revision, ids: ids, rows: rows)) }
        .onDeleteCommand { browser.requestDeletion(selected) }
        .disabled(!browser.canInteract)
        .overlay {
            if rows.isEmpty {
                if browser.loading { ProgressView("正在读取对话…") }
                else if browser.filter != .init() {
                    AppEmptyState("没有匹配的对话", symbol: "magnifyingglass", description: "请检查工作目录、关键词和归档状态。", actionTitle: "清除筛选") {
                        browser.updateFilter { $0 = .init() }
                    }
                } else { AppEmptyState("没有对话", symbol: "bubble.left.and.bubble.right", description: "尚未找到本机的 Codex 对话。", actionTitle: "重新扫描", action: rescan) }
            }
        }
    }

    @ViewBuilder private func actions(_ request: Request) -> some View {
        let disabled = request.items.isEmpty || !browser.canInteract
        Button("在访达中显示工作目录", systemImage: "folder") { reveal(request) }
            .disabled(disabled || !browser.ready || request.items.allSatisfy { $0.cwd.isEmpty })
        AppCopyButton("复制对话 ID", text: { browser.copiedIDs(request) }).disabled(disabled)
        Button("删除 \(request.items.count) 个对话…", role: .destructive) { browser.requestDeletion(request) }
            .disabled(disabled || !browser.ready)
    }

    private func showDirectories() {
        guard browser.canInteract, !browser.chats.isEmpty else { return }
        browser.showsDirectories = true
    }

    private func reveal(_ request: Request) {
        browser.reveal(request, exists: { FileManager.default.fileExists(atPath: $0) }) { paths in
            NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
        }
    }

    private func rescan() {
        guard browser.canInteract else { return }
        Task { await refresh() }
    }

    private func refresh() async {
        await browser.refresh(using: load)
        if browser.ready { reportCounts() }
    }

    private func reportCounts() { onCounts?(browser.chats.count, browser.chats.filter(\.isArchived).count) }
}
