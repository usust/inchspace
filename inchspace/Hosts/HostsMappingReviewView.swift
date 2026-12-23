import SwiftUI

struct HostsMappingReviewView: View {
    let document: HostsDocument?
    @Environment(\.dismiss) private var dismiss
    @State private var review: HostsMappingReview?
    @State private var oversized = false

    var body: some View {
        AppEditorSheet("复核重复与多地址", subtitle: "仅复核已载入且已启用的映射，不受主表筛选影响。", width: AppTokens.sheetWide) {
            VStack(spacing: AppTokens.rowGap) {
                content
            }
            .frame(maxWidth: .infinity).frame(height: 350)
            .padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.rowGap)
        } footer: {
            Text("只读复核，不查询 DNS 或修改 Hosts。")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .task {
            guard let document else { return }
            do {
                let result = try await HostsMappingReview.analyze(document)
                try Task.checkCancellation()
                review = result
            } catch is CancellationError {
                return
            } catch {
                oversized = true
            }
        }
    }

    @ViewBuilder private var content: some View {
        if document == nil {
            ContentUnavailableView("当前映射不可用", systemImage: "exclamationmark.triangle",
                                   description: Text("关闭后请刷新 Hosts，成功载入后再复核。"))
        } else if oversized {
            ContentUnavailableView("超出复核上限", systemImage: "exclamationmark.triangle",
                                   description: Text("启用映射中的主机名超过 10 万项，包含别名。已停止复核。"))
        } else if let review {
            if review.lines.isEmpty {
                ContentUnavailableView("没有可复核的映射", systemImage: "list.bullet.rectangle",
                                       description: Text("已载入的 Hosts 中没有识别到启用的映射。"))
            } else if review.groups.isEmpty {
                ContentUnavailableView("未发现重复或多地址", systemImage: "checkmark.circle",
                                       description: Text("已复核 \(review.lines.count) 行启用映射。IPv4 和 IPv6 分开统计。"))
            } else {
                HostsReviewGroups(review: review)
            }
        } else {
            ProgressView("正在复核映射…")
        }
    }
}

private struct HostsReviewGroups: View {
    typealias Group = HostsMappingReview.Group
    let review: HostsMappingReview
    @Environment(\.dismiss) private var dismiss
    @State private var query = Query()
    @State private var applied: Query?
    @State private var groups: [Group] = []
    @State private var selected = 0
    @FocusState private var groupsFocused: Bool
    @State private var fullLine: HostsMappingReview.Line?

    private struct Query: Hashable {
        var filter = HostsMappingReview.Filter.all
        var search = ""
    }

    var body: some View {
        HStack {
            LocalToolSearchField(prompt: "搜索分组主机名或 IP", text: $query.search, findTitle: "搜索复核结果",
                                 onCancel: { if query.search.isEmpty { dismiss() } else { query.search = "" } },
                                 onMove: move)
            Spacer()
            Picker("复核类别", selection: $query.filter) {
                ForEach(HostsMappingReview.Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        HStack {
            Text("已复核 \(review.lines.count) 行 · 重复 \(review.duplicates) 项 · 多地址 \(review.multiple) 组")
            Spacer()
            if applied == query { Text("显示 \(groups.count) / \(review.groups.count) 组") }
        }.font(.callout).monospacedDigit()
        results
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: query) { [query] in
                do {
                    if !query.search.isEmpty { try await Task.sleep(for: .milliseconds(120)) }
                    let matches = try await review.matching(query.filter, search: query.search)
                    try Task.checkCancellation()
                    groups = matches
                    selected = 0
                    applied = query
                } catch { return }
            }
            .sheet(item: $fullLine) { HostsReviewFullLine(line: $0) }
        Text("同一主机名按 IPv4 和 IPv6 分组。相同地址每多出现一次算一项重复。多地址可能是正常配置，两类可以重叠。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var results: some View {
        if applied != query {
            ProgressView()
        } else if groups.isEmpty {
            ContentUnavailableView {
                Label("没有匹配的分组", systemImage: "magnifyingglass")
            } actions: {
                Button("清除筛选") { query = Query() }
            }
        } else {
            HStack(spacing: 0) {
                groupList(groups).frame(width: 220)
                Divider()
                if groups.indices.contains(selected) {
                    details(groups[selected]).id(groups[selected].id)
                }
            }.appSurface().id(query)
        }
    }

    private func move(by step: Int) -> Bool {
        guard applied == query, !groups.isEmpty else { return false }
        selected = min(groups.count - 1, max(0, selected + step))
        return true
    }

    private func groupList(_ groups: [Group]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(groups.indices, id: \.self) { index in
                        let group = groups[index]
                        Button {
                            selected = index
                            groupsFocused = true
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: excerpt(group.hostname, limit: 256))
                                    .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                HStack(spacing: 6) {
                                    Text(group.family.rawValue)
                                    if group.duplicateCount > 0 { Text("重复 \(group.duplicateCount)") }
                                    if group.addressCount > 1 { Text("多地址 \(group.addressCount)") }
                                }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.accentColor.opacity(index == selected ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(index == selected ? .isSelected : [])
                    }
                }.padding(6)
            }
            .focusable().focused($groupsFocused).accessibilityLabel("复核分组")
            .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                move(by: key.key == .downArrow ? 1 : -1) ? .handled : .ignored
            }
            .onChange(of: selected) { _, index in proxy.scrollTo(index) }
        }
    }

    private func details(_ group: Group) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("相关原始行 · \(group.matches.count) 行 · \(group.addressCount) 个地址")
                .font(.callout.weight(.medium)).monospacedDigit().padding(AppTokens.rowGap)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(group.matches) { match in
                        VStack(alignment: .leading, spacing: 8) {
                            sourceLine(match)
                            if match.id != group.matches.last?.id { Divider() }
                        }
                    }
                }.padding(AppTokens.rowGap)
            }
        }
    }

    private func sourceLine(_ match: HostsMappingReview.Match) -> some View {
        let line = review.lines[match.lineIndex]
        let long = line.raw.unicodeScalars.prefix(181).count > 180
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("第 \(line.number) 行").monospacedDigit()
                if line.isSystem { Label("系统保护", systemImage: "lock.fill") }
                if match.count > 1 { Text("本行 \(match.count) 次") }
                Spacer()
                if long {
                    Button("查看完整行…") { fullLine = line }.buttonStyle(.link).foregroundStyle(Color.accentColor)
                }
            }.font(.caption).foregroundStyle(.secondary)
            if long {
                Text(verbatim: excerpt(line.address, limit: 80) + "  " + excerpt(match.alias, limit: 256))
                    .font(.callout.monospaced().weight(.medium)).textSelection(.enabled)
            }
            Text(verbatim: excerpt(line.raw, limit: 180)).font(.callout.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func excerpt(_ text: String, limit: Int) -> String {
        let prefix = text.unicodeScalars.prefix(limit)
        return prefix.endIndex == text.endIndex ? text : String(prefix) + "…"
    }
}

private struct HostsReviewFullLine: View {
    let line: HostsMappingReview.Line
    @Environment(\.dismiss) private var dismiss
    @State private var segments: [String] = []

    var body: some View {
        AppEditorSheet("第 \(line.number) 行", subtitle: "仅为便于阅读而分段显示。", width: AppTokens.sheetStandard) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(segments.indices, id: \.self) { index in
                        Text(verbatim: segments[index]).font(.callout.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 280).padding(.horizontal, AppTokens.compactMargin)
        } footer: {
            Button("返回复核") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .task { segments = (try? await line.segments()) ?? [] }
    }
}
