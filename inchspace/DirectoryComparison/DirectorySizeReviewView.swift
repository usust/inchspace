import SwiftUI

/// Read-only capacity changes from one completed directory comparison.
///
/// The view only uses the immutable review. It never reads either directory
/// again and has no action that can modify a file.
struct DirectorySizeReviewView: View {
    let review: DirectorySizeReview
    let onBack: () -> Void

    var body: some View {
        DirectorySizeReviewContent(review: review, onBack: onBack)
            .id(review.id)
    }
}

private struct DirectorySizeReviewContent: View {
    let review: DirectorySizeReview
    let onBack: () -> Void

    @State private var direction: DirectorySizeReview.Direction
    @State private var page = 0
    @State private var selection: Data?
    @State private var detail: DirectoryComparison.Row?
    @FocusState private var focusedPage: PageFocus?

    private enum PageFocus: Hashable {
        case rows(DirectorySizeReview.Direction, Int)
    }

    init(review: DirectorySizeReview, onBack: @escaping () -> Void) {
        self.review = review
        self.onBack = onBack
        let initial: DirectorySizeReview.Direction = review.count(.increase) > 0 ? .increase : .decrease
        _direction = State(initialValue: initial)
    }

    private var pageResult: DirectoryComparison.Page {
        review.page(page, direction: direction)
    }

    private var selectedRow: DirectoryComparison.Row? {
        pageResult.rows.first { $0.id == selection }
    }

    var body: some View {
        let result = pageResult
        AppEditorSheet("容量变化", subtitle: "完整快照共 \(review.totalRows) 项，未比较 \(review.skippedCount) 项。按大小差值从大到小排列。", width: AppTokens.sheetWide,
                       tool: .directoryComparison) {
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                summary
                HStack(spacing: AppTokens.inlineGap) {
                    Picker("方向", selection: $direction) {
                        ForEach(DirectorySizeReview.Direction.allCases, id: \.self) { item in
                            Text("\(item.rawValue)（\(review.count(item)) 项）").tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: direction) { _, _ in
                        page = 0
                        selection = nil
                    }
                    Spacer(minLength: 0)
                    if result.pages > 1 {
                        Button("上一页") { movePage(-1, pageCount: result.pages) }
                            .disabled(result.index == 0)
                            .keyboardShortcut(.pageUp, modifiers: .command)
                        Text("\(result.index + 1)/\(result.pages) 页").font(.callout).monospacedDigit()
                        Button("下一页") { movePage(1, pageCount: result.pages) }
                            .disabled(result.index + 1 >= result.pages)
                            .keyboardShortcut(.pageDown, modifiers: .command)
                    }
                }
                if result.rows.isEmpty {
                    emptyState
                } else {
                    rows(result)
                }
                Text("按普通文件的逻辑大小统计，硬链接按路径计数，不能据此判断磁盘占用。目录和缺失项按 0 B 计，零字节文件计入文件数。跳过未比较项及其子树，大小相同的文件不列出。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
            .frame(height: 324, alignment: .top)
        } footer: {
            if !result.rows.isEmpty {
                Button("查看详情") { detail = selectedRow }
                    .disabled(selectedRow == nil).help("查看完整相对路径和字节数（回车）")
            }
            Button("返回目录对比", systemImage: "chevron.backward", action: onBack)
                .keyboardShortcut(.cancelAction)
        }
        .interactiveDismissDisabled()
        .sheet(item: $detail) { row in
            DirectorySizeReviewDetail(row: row)
        }
    }

    private var summary: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: AppTokens.rowGap) {
                figure("A · \(review.a.files) 个文件", bytes(review.a.bytes))
                figure("B · \(review.b.files) 个文件", bytes(review.b.bytes))
                figure("净变化 B − A", signedBytes(review.difference))
            }
            VStack(spacing: 3) {
                LabeledContent("A · \(review.a.files) 个文件", value: bytes(review.a.bytes))
                LabeledContent("B · \(review.b.files) 个文件", value: bytes(review.b.bytes))
                LabeledContent("净变化 B − A", value: signedBytes(review.difference))
            }
        }
        .monospacedDigit().padding(AppTokens.rowGap)
        .appSurface()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "A \(review.a.files) 个文件，逻辑大小 \(bytes(review.a.bytes))。B \(review.b.files) 个文件，逻辑大小 \(bytes(review.b.bytes))。净变化 \(signedBytes(review.difference))。未比较 \(review.skippedCount) 项，共 \(review.totalRows) 项。"))
    }

    private func figure(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title).font(.callout).foregroundStyle(.secondary)
            Text(verbatim: value).font(.headline)
        }.fixedSize().frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func rows(_ pageResult: DirectoryComparison.Page) -> some View {
        Group {
            List(pageResult.rows, selection: $selection) { row in
                DirectorySizeReviewRow(row: row)
                    .tag(row.id)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        selection = row.id
                        detail = row
                    }
            }
            .listStyle(.inset)
            .focused($focusedPage, equals: .rows(direction, pageResult.index))
            .id(PageFocus.rows(direction, pageResult.index))
            .onKeyPress(.return) {
                guard let row = selectedRow else { return .ignored }
                detail = row
                return .handled
            }
            .task(id: PageFocus.rows(direction, pageResult.index)) {
                guard !Task.isCancelled else { return }
                selection = pageResult.rows.first?.id
                focusedPage = .rows(direction, pageResult.index)
            }
            .appSurface()
        }
    }

    private var emptyState: some View {
        VStack(spacing: AppTokens.inlineGap) {
            if review.totalRows == 0 {
                Label("两个目录没有可计入的条目", systemImage: "folder")
                Text("没有可用于容量统计的普通文件。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if review.skippedCount == review.totalRows {
                Label("全部条目未比较", systemImage: "questionmark.folder")
                Text("未比较项及其遮蔽子树没有可靠的文件大小，无法生成容量榜。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if review.a.files == 0 && review.b.files == 0 {
                Label("可比较项都是目录", systemImage: "folder")
                Text("目录只比较结构和类型，没有可用于容量统计的普通文件。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if review.a.bytes == 0 && review.b.bytes == 0 {
                Label("仅有零字节文件", systemImage: "doc")
                Text("零字节文件仍计入文件数，但不会产生容量变化。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if review.count(.increase) == 0 && review.count(.decrease) == 0 {
                Label("文件大小相同", systemImage: "equal.circle")
                Text("已比较的路径没有大小差异。仅修改时间变化也不列入榜单。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Label("当前方向没有容量变化", systemImage: "chart.bar.xaxis")
                let other: DirectorySizeReview.Direction = direction == .increase ? .decrease : .increase
                Button("查看\(other.rawValue)") {
                    direction = other
                    page = 0
                    selection = nil
                }
                .buttonStyle(.link)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .multilineTextAlignment(.center)
    }

    private func movePage(_ offset: Int, pageCount: Int) {
        let last = max(0, pageCount - 1)
        page = min(last, max(0, page + offset))
        selection = nil
    }

    private func bytes(_ value: Int128) -> String {
        "\(value) B"
    }

    private func signedBytes(_ value: Int128) -> String {
        value >= 0 ? "+\(value) B" : "\(value) B"
    }
}

private struct DirectorySizeReviewRow: View {
    let row: DirectoryComparison.Row

    var body: some View {
        let delta = row.sizeDifference.map { $0 >= 0 ? "+\($0) B" : "\($0) B" } ?? "无容量变化"
        let summary = "\(row.path)，\(row.title)，容量变化 \(delta)，A \(item(row.a))，B \(item(row.b))"
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: AppTokens.inlineGap) {
                Text(verbatim: row.path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(Text(verbatim: row.path))
                Spacer(minLength: 0)
                Text(verbatim: row.title).foregroundStyle(.secondary).lineLimit(1)
                Text(verbatim: delta).monospacedDigit().fontWeight(.medium)
            }
            Text(verbatim: "A  \(item(row.a)) · B  \(item(row.b))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .font(.callout)
        .frame(minHeight: AppTokens.minRowHeight, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: summary))
        .accessibilityHint("双击或按回车查看完整路径和属性")
    }

    private func item(_ item: DirectoryComparison.Item?) -> String {
        guard let item else { return "无此项，按 0 B 计" }
        switch item {
        case let .file(bytes, _, _): return "文件，\(bytes) B"
        case .directory: return "目录，按 0 B 计"
        case let .skipped(reason): return "未比较，\(reason)"
        }
    }
}

private struct DirectorySizeReviewDetail: View {
    let row: DirectoryComparison.Row
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AppEditorSheet("容量变化详情", subtitle: row.title, width: AppTokens.sheetStandard,
                       tool: .directoryComparison) {
            ScrollView {
                VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                    section("相对路径", value: row.path)
                    section("文件夹 A", value: item(row.a))
                    section("文件夹 B", value: item(row.b))
                    section("容量变化", value: delta)
                    Text("目录或缺失项在另一侧按 0 B 计。此处只展示快照中的逻辑大小，不读取正文，不代表磁盘占用。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .bottom], AppTokens.compactMargin)
                .textSelection(.enabled)
            }
            .frame(height: 264)
        } footer: {
            Button("返回容量变化", systemImage: "chevron.backward", action: dismiss.callAsFunction)
                .keyboardShortcut(.cancelAction)
        }
    }

    private var delta: String {
        guard let value = row.sizeDifference else { return "无容量变化" }
        return value >= 0 ? "+\(value) B" : "\(value) B"
    }

    private func section(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(verbatim: value)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "\(title)，\(value)"))
        }
    }

    private func item(_ item: DirectoryComparison.Item?) -> String {
        guard let item else { return "无此项，按 0 B 计" }
        switch item {
        case let .file(bytes, _, _): return "文件，\(bytes) B"
        case .directory: return "目录，按 0 B 计"
        case let .skipped(reason): return "未比较，\(reason)"
        }
    }
}
