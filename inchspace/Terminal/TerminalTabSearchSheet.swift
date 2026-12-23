import AppKit
import SwiftUI

struct TerminalTabSearchSheet: View {
    @ObservedObject var manager: TerminalManager
    let savedOrder: String
    let select: (TerminalTabSearch.Target, String) -> Void
    let cancel: () -> Void

    var body: some View {
        let order = TerminalTabOrder(sessions: manager.sessions, saved: savedOrder)
        let rows = order.ids.compactMap(manager.session(id:)).enumerated().map { index, session in
            TerminalTabSearch.Row(session, number: index + 1, currentID: manager.selectedSessionID)
        }
        TerminalTabSearchPanel(rows: rows, select: select, cancel: cancel)
    }
}

struct TerminalTabSearchPanel: View {
    let rows: [TerminalTabSearch.Row]
    let select: (TerminalTabSearch.Target, String) -> Void
    let cancel: () -> Void
    @State private var search: TerminalTabSearch

    init(rows: [TerminalTabSearch.Row], select: @escaping (TerminalTabSearch.Target, String) -> Void,
         cancel: @escaping () -> Void) {
        self.rows = rows
        self.select = select
        self.cancel = cancel
        _search = State(initialValue: TerminalTabSearch(rows: rows))
    }

    var body: some View {
        let matches = search.filtered(rows)
        let selected = matches.first { $0.target == search.selection }
        AppEditorSheet("查找已打开的标签页", subtitle: "仅按标签显示名称查找，不新建会话或重新连接。", width: 510, tool: .terminal) {
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                HStack {
                    LocalToolSearchField(prompt: "查找标签名称", text: Binding(get: { search.query }, set: { search.search($0, in: rows) }),
                                         focusRequest: 1, findTitle: "查找标签名称", onCancel: escape, onSubmit: submit,
                                         onMove: { step in
                        search.move(step, in: search.filtered(rows))
                        return true
                    }, literalInput: true)
                    Spacer()
                    Text("显示 \(matches.count) / \(rows.count) 个").font(.callout).monospacedDigit().fixedSize()
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(matches) { row in
                                result(row, highlighted: selected?.target == row.target)
                            }
                        }.padding(5)
                    }
                    .onChange(of: selected?.id, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                    .overlay {
                        if matches.isEmpty {
                            ContentUnavailableView {
                                Label(rows.isEmpty ? "没有已打开的标签页" : "没有匹配的标签页", systemImage: "magnifyingglass")
                            } actions: {
                                if !search.query.isEmpty { Button("清除搜索") { search.search("", in: rows) } }
                            }
                        }
                    }
                    .frame(height: 222).appSurface()
                }
                Group {
                    if search.selection != nil, selected == nil {
                        Label("所选标签页已关闭或不再匹配，请重新选择。", systemImage: "exclamationmark.triangle")
                    } else if matches.contains(where: { !$0.available }) {
                        Label("分屏尚未全部启动或正在关闭的标签页暂不可切换。", systemImage: "info.circle")
                    } else {
                        Text("用 ↑ ↓ 选择，按回车切换。按 Esc 清除搜索或关闭。")
                    }
                }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.rowGap)
        } footer: {
            Button("取消", action: cancel)
            Button("切换标签页", action: submit).buttonStyle(.borderedProminent)
                .disabled(search.target(in: matches) == nil)
        }
        .searchSheetEscape(perform: escape)
    }

    private func result(_ row: TerminalTabSearch.Row, highlighted: Bool) -> some View {
        Button { search.highlight(row.target) } label: {
            HStack(spacing: AppTokens.inlineGap) {
                Text("\(row.number)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(minWidth: 20, alignment: .trailing)
                Image(systemName: row.remote ? "server.rack" : "laptopcomputer").frame(width: 20)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: row.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 5) {
                        if row.color != .none { Circle().fill(row.color.color).frame(width: 8, height: 8) }
                        Text(row.details).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if row.current { Text("当前").font(.callout).foregroundStyle(.secondary).fixedSize() }
                if !row.available { AppStatusBadge("暂不可切换", severity: .pending).fixedSize() }
                Image(systemName: "checkmark").foregroundStyle(Color.accentColor).opacity(highlighted ? 1 : 0)
            }
            .padding(.horizontal, AppTokens.inlineGap).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .background(Color.accentColor.opacity(highlighted ? 0.13 : 0), in: .rect(cornerRadius: AppTokens.radiusControl))
        }
        .buttonStyle(AppCardButtonStyle())
        .help(row.title)
        .accessibilityLabel(Text(verbatim: "第 \(row.number) 个，\(row.title)，\(row.details)"))
        .accessibilityValue((row.current ? "当前标签页，" : "") + (row.available ? "可切换" : "暂不可切换"))
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }

    private func submit() {
        guard (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
              let target = search.target(in: search.filtered(rows)) else { return }
        select(target, search.query)
    }

    private func escape() {
        guard (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return }
        if search.query.isEmpty { cancel() }
        else { search.search("", in: rows) }
    }
}
