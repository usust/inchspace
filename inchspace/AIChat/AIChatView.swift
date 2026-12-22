import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AIChatView: WorkspacePage {
    let store: AIChatStore
    @ObservedObject var settings: TerminalAISettings
    var bitwarden: BitwardenStore = .shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @AppStorage("aiChat.historyVisible") private var historyVisible = true
    @State private var compact = false
    @State private var overlay = false
    @State private var query = ""
    @State private var searchPreview: AIChatSearchMatch?
    @State private var searchRequest = 0
    @State private var focusRequest = 0
    @State private var renaming: AIChatSession?
    @State private var newTitle = ""
    @State private var deleting: AIChatSession?
    @State private var copySuccess: UUID?

    private var showingHistory: Bool { compact ? overlay : historyVisible }

    var pageContent: some View {
        Group {
            if let chat = store.selected {
                workspace(chat)
            } else if let error = store.startError {
                AppEmptyState("无法打开对话记录", symbol: "exclamationmark.triangle", description: error,
                              actionTitle: "重试", action: { Task { await store.start(settings: settings) } })
            } else {
                ProgressView("正在读取对话…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onGeometryChange(for: Bool.self) { $0.size.width < 840 } action: { value in
            guard compact != value else { return }
            // A remounted search field must not replay an earlier Find command.
            searchRequest = 0
            compact = value
            overlay = false
        }
        .onChange(of: showingHistory) { _, visible in
            if !visible {
                searchRequest = 0
                if searchPreview == nil { focusRequest += 1 }
            }
        }
        .onChange(of: query) { _, value in
            if value.trimmingCharacters(in: .whitespacesAndNewlines) != searchPreview?.query { searchPreview = nil }
        }
        .onChange(of: store.selected?.id) { searchPreview = nil }
        .onChange(of: store.historyRevision) {
            if let searchPreview, !store.sessions.contains(where: { $0.id == searchPreview.id }) {
                self.searchPreview = nil
            }
        }
        .navigationTitle("AI 对话")
        .appCommands {
            if store.selected != nil {
                AppCommand("新建对话", key: "n", action: newChat)
                AppCommand("搜索历史对话", key: "f") {
                    if !showingHistory { toggleHistory() }
                    searchRequest += 1
                }
            }
        }
        .onExitCommand {
            guard enabled else { return }
            if overlay { overlay = false }
            else if searchPreview != nil || !query.isEmpty { closeSearch() }
            else if let chat = store.selected { store.stop(chat) }
        }
        .task { await store.start(settings: settings) }
        .onDisappear {
            guard let chat = store.selected else { return }
            chat.bitwardenLookup = nil
            store.flushDraft(in: chat)
        }
        .alert("重命名对话", isPresented: presented($renaming), presenting: renaming) { chat in
            TextField("对话标题", text: $newTitle)
            Button("取消", role: .cancel) {}
            Button("保存") { store.rename(chat, to: newTitle) }
                .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("删除对话？", isPresented: presented($deleting), presenting: deleting) { chat in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { store.delete(chat) }
        } message: { chat in
            Text("将删除本机的“\(chat.info.title)”及全部消息和草稿。\(chat.info.isGenerating ? "正在生成的回答也会停止。" : "")此操作无法撤销。")
        }
    }

    private func presented(_ item: Binding<AIChatSession?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func workspace(_ chat: AIChatSession) -> some View {
        HStack(spacing: 0) {
            if !compact && historyVisible { history; Divider() }
            VStack(spacing: 0) {
                header(chat)
                Divider().opacity(0.65)
                if let error = store.writes.error {
                    AppBanner(error, severity: .error, retry: store.writes.resume)
                        .padding(AppTokens.inlineGap)
                }
                if let notice = store.notice {
                    AppBanner(notice, severity: .warning, actionTitle: "关闭", retry: { store.notice = nil })
                        .padding(AppTokens.inlineGap)
                }
                AIChatConversationView(store: store, chat: chat, settings: settings, focusRequest: focusRequest)
                    .id(chat.id)
                    .environment(bitwarden)
            }
            .disabled(searchPreview != nil).accessibilityHidden(searchPreview != nil)
            .overlay {
                if let searchPreview, let result = store.sessions.first(where: { $0.id == searchPreview.id }) {
                    AIChatSearchReader(database: store.database, match: searchPreview, title: result.info.title,
                                       showingHistory: showingHistory, toggleHistory: toggleHistory, close: closeSearch) { sequence in
                        store.openSearchHit(result, sequence: sequence)
                        closeSearch()
                    }
                    .id(searchPreview.id)
                }
            }
            .disabled(overlay || !enabled).accessibilityHidden(overlay)
        }
        .overlay(alignment: .leading) {
            if compact && overlay {
                Color.black.opacity(0.10).onTapGesture { toggleHistory() }.accessibilityHidden(true)
                history.background(.background).shadow(color: .black.opacity(0.10), radius: 10, x: 4)
                    .transition(.move(edge: .leading))
            }
        }
        .clipped()
    }

    private var history: some View {
        AIChatSidebar(store: store, query: $query, searchRequest: searchRequest,
                      previewID: searchPreview?.id, newChat: newChat) { chat, match in
            searchPreview = match
            overlay = false
            if match == nil {
                store.select(chat)
                focusRequest += 1
            }
        } actions: { chat in
            actions(chat)
        }
        .frame(width: compact ? 260 : 232)
        .background(AppTokens.surfaceInset.opacity(0.55))
    }

    private func header(_ chat: AIChatSession) -> some View {
        HStack(spacing: AppTokens.rowGap) {
            Button(showingHistory ? "收起会话列表" : "展开会话列表", systemImage: "sidebar.left", action: toggleHistory)
                .help(showingHistory ? "收起会话列表" : "展开会话列表")
                .accessibilityIdentifier("aiChat.toggleHistory")
            if !showingHistory {
                Button("新建对话", systemImage: "square.and.pencil", action: newChat).help("新建对话（⌘N）")
            }
            Text(chat.info.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                .help(chat.info.title).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if bitwarden.phase == .ready {
                Text(bitwarden.automaticUnlock ? "密码库 · 自动解锁" : "密码库已解锁")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Button("查询 Bitwarden 密码", systemImage: bitwarden.phase == .ready ? "key.horizontal.fill" : "key.horizontal") {
                chat.bitwardenLookup = chat.bitwardenLookup == nil ? BitwardenChatLookup() : nil
            }
            .foregroundStyle(chat.bitwardenLookup == nil ? Color.primary : Color.accentColor)
            .help(chat.bitwardenLookup == nil ? "在对话中查询 Bitwarden 密码，仅在本机处理" : "收起本机密码查询")
            .disabled(chat.info.isGenerating)
            .accessibilityIdentifier("aiChat.openBitwarden")
            Menu("更多对话操作", systemImage: "ellipsis.circle") {
                actions(chat)
                Divider()
                Button("管理 AI 服务商…", systemImage: "gearshape") { Self.openSettings() }
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("更多对话操作")
        }
        .buttonStyle(.plain).labelStyle(.iconOnly).font(.system(size: 16))
        .padding(.horizontal, AppTokens.compactMargin).frame(height: 56)
        .overlay {
            if copySuccess != nil {
                Label("已复制对话", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
                    .padding(8).background(.regularMaterial, in: Capsule())
            }
        }
        .task(id: copySuccess) {
            guard copySuccess != nil else { return }
            do { try await Task.sleep(for: .seconds(2)); copySuccess = nil } catch {}
        }
    }

    @ViewBuilder private func actions(_ chat: AIChatSession) -> some View {
        Button(chat.info.isPinned ? "取消置顶" : "置顶", systemImage: chat.info.isPinned ? "pin.slash" : "pin") {
            store.togglePin(chat)
        }
        Button("重命名…", systemImage: "pencil") { newTitle = chat.info.title; renaming = chat }
        Divider()
        Button("复制对话", systemImage: "doc.on.doc") { export(chat, copy: true) }.disabled(chat.info.messageCount == 0)
        Button("导出 Markdown…", systemImage: "square.and.arrow.up") { export(chat, copy: false) }
            .disabled(chat.info.messageCount == 0)
        Divider()
        Button("删除对话…", systemImage: "trash", role: .destructive) { deleting = chat }
    }

    private func toggleHistory() {
        withAnimation(reduceMotion ? nil : AppMotion.feedback) {
            if compact { overlay.toggle() } else { historyVisible.toggle() }
        }
    }

    private func newChat() {
        closeSearch()
        store.newChat()
    }

    private func closeSearch() {
        searchPreview = nil
        query = ""
        overlay = false
        focusRequest += 1
    }

    static func openSettings() {
        NotificationCenter.default.post(name: .inchspaceOpenSettings, object: nil, userInfo: ["tab": SettingsTab.ai.rawValue])
    }

    private func export(_ chat: AIChatSession, copy: Bool) {
        Task {
            do {
                let text = try await store.transcript(chat)
                if copy {
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(text, forType: .string) {
                        copySuccess = UUID()
                    } else {
                        copySuccess = nil
                        store.notice = "无法复制对话，请重试。"
                    }
                    return
                }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = chat.info.title.replacingOccurrences(of: "/", with: "-") + ".md"
                panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
                guard await panel.begin() == .OK, let url = panel.url else { return }
                try await Task.detached { try text.write(to: url, atomically: true, encoding: .utf8) }.value
            } catch { store.notice = "无法导出对话。\(error.localizedDescription)" }
        }
    }
}
