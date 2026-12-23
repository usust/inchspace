import SwiftUI

struct CodexChatDirectoriesView: View {
    let groups: [CodexChatDirectory.Summary]
    let current: CodexChatDirectory?
    let apply: (CodexChatDirectory?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selected: CodexChatDirectory?

    var body: some View {
        let matches = groups.filter { group in
            search.isEmpty || group.id.path.localizedCaseInsensitiveContains(search)
                || (group.id.bytes.isEmpty && group.id.label.localizedCaseInsensitiveContains(search))
        }
        let active = matches.first { $0.id == selected } ?? matches.first
        AppEditorSheet("按工作目录浏览", subtitle: "统计全部已载入对话。选定目录后保留关键词和归档筛选。") {
            VStack(spacing: AppTokens.inlineGap) {
                HStack {
                    LocalToolSearchField(prompt: "搜索工作目录", text: $search, focusRequest: 1, findTitle: "搜索工作目录",
                                         onCancel: { if search.isEmpty { dismiss() } else { search = "" } },
                                         onSubmit: { if let active { choose(active.id) } }, onMove: { step in
                        guard let index = matches.firstIndex(where: { $0.id == active?.id }) else { return false }
                        selected = matches[min(matches.count - 1, max(0, index + step))].id
                        return true
                    }, literalInput: true)
                    Spacer()
                    Text("显示 \(matches.count) / \(groups.count) 组").font(.callout).monospacedDigit()
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(matches) { group in
                                row(group, highlighted: group.id == active?.id)
                            }
                        }.padding(5)
                    }
                    .onChange(of: active?.id, initial: true) { _, id in if let id { proxy.scrollTo(id) } }
                    .overlay {
                        if matches.isEmpty {
                            ContentUnavailableView {
                                Label("没有匹配的工作目录", systemImage: "magnifyingglass")
                            } actions: { Button("清除搜索") { search = "" } }
                        }
                    }
                    .frame(height: 275).appSurface()
                }
            }.padding(.horizontal, AppTokens.compactMargin)
        } footer: {
            if current != nil { Button("查看全部目录") { choose(nil) } }
            Spacer()
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(search.isEmpty ? .cancelAction : nil)
            Button("仅查看此目录") { if let active { choose(active.id) } }
                .disabled(active == nil).keyboardShortcut(.defaultAction)
        }
        .onAppear { selected = current }
        .onChange(of: search) { selected = nil }
        .onExitCommand { if search.isEmpty { dismiss() } else { search = "" } }
    }

    private func row(_ group: CodexChatDirectory.Summary, highlighted: Bool) -> some View {
        Button { selected = group.id } label: {
            HStack(spacing: AppTokens.inlineGap) {
                Image(systemName: group.id.bytes.isEmpty ? "folder.badge.questionmark" : "folder")
                    .foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: group.id.label).font(.callout.monospaced().weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text("未归档 \(group.current) · 已归档 \(group.archived)")
                        Spacer()
                        Text("最近更新 \(Date(timeIntervalSince1970: group.updatedAt).formatted(date: .numeric, time: .shortened))")
                    }.foregroundStyle(.secondary).font(.caption).monospacedDigit()
                }
                if highlighted { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true) }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(highlighted ? 0.14 : 0), in: .rect(cornerRadius: AppTokens.radiusCard))
        }.buttonStyle(AppCardButtonStyle()).accessibilityAddTraits(highlighted ? .isSelected : [])
    }

    private func choose(_ directory: CodexChatDirectory?) {
        apply(directory)
        dismiss()
    }
}
