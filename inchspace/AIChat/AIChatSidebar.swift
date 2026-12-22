import SwiftUI

enum AIChatGroup: String, CaseIterable {
    case pinned = "置顶", today = "今天", yesterday = "昨天", week = "最近七天", older = "更早"

    static func group(for info: AIChatConversation, now: Date = Date(), calendar: Calendar = .current) -> Self {
        if info.isPinned { return .pinned }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: info.updatedAt),
                                           to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case ...0: return .today
        case 1: return .yesterday
        case 2..<7: return .week
        default: return .older
        }
    }
}

struct AIChatSidebar<Actions: View>: View {
    let store: AIChatStore
    @Binding var query: String
    let searchRequest: Int
    let previewID: UUID?
    let newChat: () -> Void
    let select: (AIChatSession, AIChatSearchMatch?) -> Void
    @ViewBuilder let actions: (AIChatSession) -> Actions
    @State private var groups: [AIChatGroup: [AIChatSession]] = [:]
    @State private var matches: [UUID: AIChatSearchMatch] = [:]
    @State private var completed: Search?
    @State private var pendingSubmit: String?
    @State private var searchError: String?

    private struct Search: Equatable {
        let text: String
        let revision: Int
    }

    private var search: Search {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return Search(text: term, revision: term.isEmpty ? 0 : store.historyRevision)
    }

    var body: some View {
        let search = search
        let searching = !search.text.isEmpty && completed != search
        let visible = search.text.isEmpty ? groups : groups.mapValues { items in
            items.filter { !searching && matches[$0.id] != nil }
        }
        let first = AIChatGroup.allCases.lazy.compactMap { visible[$0]?.first }.first
        VStack(alignment: .leading, spacing: 0) {
            Button(action: newChat) {
                HStack(spacing: AppTokens.inlineGap) {
                    Image(systemName: "square.and.pencil").font(.system(size: 15, weight: .medium))
                    Text("新建对话").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text("⌘N").font(.callout).opacity(0.75).accessibilityHidden(true)
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, AppTokens.rowGap).frame(height: 34)
                .background(Color.accentColor.opacity(0.09), in: .rect(cornerRadius: AppTokens.radiusControl))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).padding(.horizontal, AppTokens.rowGap).frame(height: 56)
            .help("新建对话（⌘N）").accessibilityIdentifier("aiChat.new")
            LocalToolSearchField(prompt: "搜索历史对话", text: $query, focusRequest: searchRequest,
                                 onCancel: { query = "" }, onSubmit: {
                let current = self.search
                guard !current.text.isEmpty else { return }
                if completed != current {
                    // Return can arrive before the debounce interval has elapsed.
                    pendingSubmit = current.text
                } else if search == current, let first, let match = matches[first.id] {
                    select(first, match)
                }
            })
                .padding(.horizontal, AppTokens.rowGap).padding(.bottom, 8)
            if let searchError {
                Text(searchError).foregroundStyle(.secondary).padding()
            } else if first == nil {
                VStack(spacing: 10) {
                    if searching { ProgressView().controlSize(.small) }
                    else {
                        Image(systemName: search.text.isEmpty ? "bubble.left.and.text.bubble.right" : "magnifyingglass")
                            .font(.title2).foregroundStyle(.tertiary).accessibilityHidden(true)
                        Text(search.text.isEmpty ? "发送消息后，对话记录\n会保存在这台 Mac 上" : "没有匹配的对话")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3)
                        if !search.text.isEmpty {
                            Button("清除搜索") { query = "" }.buttonStyle(.link)
                        }
                    }
                }
                .frame(maxWidth: .infinity).padding(.top, 44)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(AIChatGroup.allCases, id: \.self) { group in
                                if let items = visible[group], !items.isEmpty {
                                    Text(group.rawValue).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                                        .padding(.leading, 10).padding(.top, 12).padding(.bottom, 3)
                                        .accessibilityAddTraits(.isHeader)
                                    ForEach(items) { chat in
                                        let match = search.text.isEmpty ? nil : matches[chat.id]
                                        let selected = match == nil ? store.selected === chat : previewID == chat.id
                                        AIChatRow(info: chat.info, approval: chat.approval, selected: selected,
                                                  database: store.database, match: match) { select(chat, match) }
                                            .contextMenu { actions(chat) }.accessibilityActions { actions(chat) }
                                            .id(chat.id)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 9).padding(.bottom, AppTokens.rowGap)
                    }
                    .onChange(of: search.text.isEmpty ? store.selected?.id : previewID, initial: true) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: store.historyRevision, initial: true) { regroup() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in regroup() }
        .task(id: search) {
            searchError = nil
            if pendingSubmit != search.text { pendingSubmit = nil }
            guard !search.text.isEmpty else { completed = nil; matches = [:]; return }
            do {
                try await Task.sleep(for: .milliseconds(160))
                let hits = try await store.searchHistory(search.text)
                try Task.checkCancellation()
                matches = hits
                completed = search
                if pendingSubmit == search.text, self.search == search {
                    pendingSubmit = nil
                    if let first = store.sortedSessions.first(where: { !$0.info.isBlank && hits[$0.id] != nil }),
                       let match = hits[first.id] { select(first, match) }
                }
            } catch {
                if Task.isCancelled { return }
                searchError = error.localizedDescription
            }
        }
    }

    private func regroup() {
        let now = Date()
        let visible = store.sortedSessions.filter { !$0.info.isBlank }
        groups = Dictionary(grouping: visible) { AIChatGroup.group(for: $0.info, now: now) }
    }
}

private struct AIChatRow: View {
    let info: AIChatConversation
    let approval: AIChatApproval?
    let selected: Bool
    let database: AIChatPersistence
    let match: AIChatSearchMatch?
    let select: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(info.title).font(.system(size: 13, weight: selected ? .semibold : .medium))
                    Spacer(minLength: 0)
                    if let approval {
                        Label(approval.preview == nil ? "待确认" : "待分享", systemImage: "clock")
                            .font(.caption.weight(.medium)).foregroundStyle(Color.accentColor).fixedSize()
                    } else if info.isGenerating { ProgressView().controlSize(.mini).accessibilityLabel("正在生成") }
                    else if info.isPinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
                }
                HStack(spacing: 4) {
                    if let match {
                        AIChatSearchSummary(database: database, match: match, title: info.title)
                    } else if let approval { Text(approval.action.title) }
                    else {
                        if !info.draft.isEmpty { Text("草稿").foregroundStyle(Color.accentColor).fixedSize() }
                        Text(info.draft.isEmpty ? info.preview : AIChatConversation.preview(from: info.draft))
                            .truncationMode(.tail)
                    }
                }.font(.callout).foregroundStyle(.secondary)
            }
            .lineLimit(1).padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.13) : (hovered ? AppTokens.surfaceHover : .clear),
                        in: .rect(cornerRadius: AppTokens.radiusControl))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }.help(info.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct AIChatSearchSummary: View {
    let database: AIChatPersistence
    let match: AIChatSearchMatch
    let title: String
    @State private var excerpt: AIChatSearchExcerpt?

    var body: some View {
        HStack(spacing: 4) {
            if let excerpt {
                Text(excerpt.highlighted).lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(match.sequences.isEmpty ? "标题匹配" : "\(match.sequences.count) 条")
                .font(.caption.monospacedDigit()).fixedSize()
        }
        .task(id: match) {
            excerpt = nil
            if match.sequences.isEmpty {
                excerpt = AIChatSearchExcerpt(text: title, query: match.query)
            } else {
                let result = try? await database.searchExcerpt(for: match)
                if !Task.isCancelled { excerpt = result }
            }
        }
    }
}
