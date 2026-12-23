import SwiftUI

struct DirectorySkippedReviewView: View {
    typealias Review = DirectorySkippedReview

    let review: Review
    let onBack: () -> Void

    @State private var scope = Review.Scope.either
    @State private var reason: Review.Reason?
    @State private var page = 0
    @State private var selection: Data?
    @State private var detail: DirectoryComparison.Row?
    @FocusState private var focused: Bool

    private struct PageID: Hashable {
        let scope: Review.Scope
        let reason: Review.Reason?
        let index: Int
    }

    private var totals: String {
        "共 \(review.total) 条未比较路径 · 仅 A 跳过 \(review.aOnly) · 仅 B 跳过 \(review.bOnly) · 两侧都跳过 \(review.both)"
    }

    var body: some View {
        let result = review.page(page, scope: scope, reason: reason)
        let pageID = PageID(scope: scope, reason: reason, index: result.index)
        let selected = result.rows.first { $0.id == selection }
        AppEditorSheet("按原因核对未比较项", subtitle: totals, width: AppTokens.sheetWide, tool: .directoryComparison) {
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                filters
                if result.rows.isEmpty {
                    ContentUnavailableView {
                        Label("此筛选下没有未比较项", systemImage: "line.3.horizontal.decrease.circle")
                    } actions: {
                        Button("清除筛选") { scope = .either; reason = nil; changePage(0) }
                    }
                } else {
                    List(result.rows, selection: $selection) { row in
                        entry(row).tag(row.id).contentShape(Rectangle())
                            .onTapGesture(count: 2) { selection = row.id; detail = row }
                    }
                    .listStyle(.inset).appSurface().focused($focused)
                    .id(pageID)
                    .accessibilityLabel("未比较路径列表")
                    .onKeyPress(.return) {
                        guard let selected else { return .ignored }
                        detail = selected
                        return .handled
                    }
                    .task(id: pageID) {
                        guard !Task.isCancelled else { return }
                        selection = result.rows.first?.id
                        focused = true
                    }
                }
                Text("每条路径计一次。两侧原因不同时，各原因都会计入这条路径。跳过的目录可能包含整个子树，内部条目数量未知。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
            .frame(height: 324, alignment: .top)
        } footer: {
            Text("匹配 \(result.count) 项").font(.callout).monospacedDigit().foregroundStyle(.secondary)
            if result.pages > 1 {
                Button("上一页") { changePage(result.index - 1) }
                    .disabled(result.index == 0).keyboardShortcut(.pageUp, modifiers: .command)
                Text("\(result.index + 1)/\(result.pages) 页").font(.callout).monospacedDigit()
                Button("下一页") { changePage(result.index + 1) }
                    .disabled(result.index + 1 >= result.pages).keyboardShortcut(.pageDown, modifiers: .command)
            }
            Spacer(minLength: 0)
            Button("查看详情") { detail = selected }.disabled(selected == nil)
                .help("查看完整相对路径和两侧属性（回车）")
            Button("返回目录对比", systemImage: "chevron.backward", action: onBack).keyboardShortcut(.cancelAction)
        }
        .interactiveDismissDisabled()
        .sheet(item: $detail) { row in DirectoryComparisonDetail(row: row, a: nil, b: nil) }
    }

    private var filters: some View {
        HStack(spacing: AppTokens.inlineGap) {
            Picker("未比较的一侧", selection: Binding(get: { scope }, set: { value in
                if value != scope { scope = value; changePage(0) }
            })) {
                ForEach(Review.Scope.allCases, id: \.self) { side in
                    Text(side.rawValue).tag(side)
                }
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("选择哪一侧的跳过原因需要匹配。两侧都跳过的路径可在两侧分别查到。")
            Spacer(minLength: 0)
            Picker("原因", selection: Binding(get: { reason }, set: { value in
                if value != reason { reason = value; changePage(0) }
            })) {
                Text("全部原因（\(review.count(scope))）").tag(Review.Reason?.none)
                ForEach(Review.Reason.allCases, id: \.self) { value in
                    Text("\(value.rawValue)（\(review.count(scope, reason: value))）").tag(Optional(value))
                }
            }.pickerStyle(.menu).fixedSize()
        }
    }

    private func changePage(_ number: Int) {
        selection = nil
        page = number
    }

    private func entry(_ row: DirectoryComparison.Row) -> some View {
        let a = description(row.a), b = description(row.b)
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: row.path).fontWeight(.medium).truncationMode(.middle)
            HStack(spacing: AppTokens.rowGap) {
                Text(verbatim: "A  \(a)").frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "B  \(b)").frame(maxWidth: .infinity, alignment: .leading)
            }.font(.callout).foregroundStyle(.secondary)
        }
        .lineLimit(1).frame(minHeight: AppTokens.minRowHeight, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(row.path)，A \(a)，B \(b)"))
        .accessibilityHint("双击或按回车查看完整路径和属性")
        .help(Text(verbatim: row.path))
    }

    private func description(_ item: DirectoryComparison.Item?) -> String {
        switch item {
        case nil: "无此项"
        case .directory: "目录"
        case .file(let bytes, _, _): "普通文件 · \(bytes) B"
        case .skipped(let reason): "未比较 · \(reason)"
        }
    }
}
