import AppKit
import SwiftUI

struct ShortcutReferencePanel: View {
    let reference: ShortcutReference
    let close: () -> Void
    @State private var text = ""
    @State private var unavailableOnly = false
    @State private var focusRequest = 1
    @State private var scroll = ScrollPosition(edge: .top)

    var body: some View {
        let query = ShortcutReference.Query(text)
        let matches = reference.results(for: query, unavailableOnly: unavailableOnly)
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack {
                Text("键盘快捷键").font(AppTokens.pageTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("显示 \(matches.count) / \(reference.entries.count) 项")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            HStack(spacing: AppTokens.inlineGap) {
                LocalToolSearchField(prompt: "输入名称或组合，如 ⌘F、cmd+f", text: $text,
                                     focusRequest: focusRequest, findTitle: "查找快捷键",
                                     onCancel: escape, onSubmit: {}, literalInput: true)
                Spacer(minLength: 0)
                Picker("登记状态", selection: $unavailableOnly) {
                    Text("全部").tag(false)
                    Text("不可用").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    .help("仅查看当前登记为不可用的全局快捷键")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(ShortcutReference.Scope.allCases, id: \.self) { scope in
                        let entries = matches.filter { $0.scope == scope }
                        if !entries.isEmpty {
                            Text(scope.rawValue).font(.headline).foregroundStyle(.secondary)
                                .padding(.top, AppTokens.rowGap).padding(.bottom, 4)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(entries) { entry in row(entry, query: query) }
                        }
                    }
                }.padding(.horizontal, AppTokens.cardPadding).padding(.bottom, AppTokens.rowGap)
            }
            .scrollPosition($scroll)
            .onChange(of: text) { scroll.scrollTo(edge: .top) }
            .onChange(of: unavailableOnly) { scroll.scrollTo(edge: .top) }
            .overlay {
                if matches.isEmpty { emptyResults(invalid: query == .invalid) }
            }
            .appSurface()
            HStack {
                Text("键入文字查找，不录制按键。更多命令见菜单栏。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("完成", action: close)
            }
        }
        .padding(AppTokens.compactMargin).frame(width: AppTokens.sheetCompact, height: 440)
        .searchSheetEscape(perform: escape)
    }

    private func row(_ entry: ShortcutReference.Entry, query: ShortcutReference.Query) -> some View {
        let uses = reference.uses(of: entry)
        let showsAllUses = !unavailableOnly && entry.combination.map { query == .combination($0) } == true
        return HStack(spacing: AppTokens.inlineGap) {
            Text(entry.title).fixedSize(horizontal: false, vertical: true)
            if entry.unavailable { AppStatusBadge("不可用", severity: .warning).fixedSize() }
            Spacer(minLength: 0)
            if uses.count > 1, !showsAllUses {
                Button("\(uses.count) 种用途") {
                    text = entry.display
                    unavailableOnly = false
                    focusRequest += 1
                }
                .font(.callout).buttonStyle(.link).fixedSize()
                .help(uses.map { $0.scope.rawValue + " · " + $0.title }.joined(separator: "\n"))
                .accessibilityLabel("查看 \(entry.display) 的全部 \(uses.count) 种用途")
            }
            Text(verbatim: entry.display).font(.body.weight(.medium))
                .lineLimit(2).truncationMode(.middle)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(AppTokens.surfaceInset, in: .rect(cornerRadius: 5))
                .accessibilityLabel(entry.combination?.spokenName ?? entry.display)
        }
        .frame(maxWidth: .infinity, minHeight: 31, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func emptyResults(invalid: Bool) -> some View {
        ContentUnavailableView {
            if invalid { Label("请检查按键组合", systemImage: "keyboard") }
            else if unavailableOnly && text.isEmpty { Label("未发现登记失败的快捷键", systemImage: "checkmark.circle") }
            else { Label("没有匹配的快捷键", systemImage: "magnifyingglass") }
        } description: {
            if invalid { Text("键入一个主键和所需的修饰键，如 shift+cmd+p。") }
            else if unavailableOnly { Text("此筛选只显示登记为不可用的全局快捷键。") }
        } actions: {
            Button("显示全部") {
                text = ""
                unavailableOnly = false
                focusRequest += 1
            }
        }
    }

    private func escape() {
        guard (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return }
        if text.isEmpty { close() }
        else { text = "" }
    }
}
