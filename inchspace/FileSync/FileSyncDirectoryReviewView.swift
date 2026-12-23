import SwiftUI

/// A separate navigation stack for the immutable, complete preview. Going back
/// must leave the parent preview's search, filter and page untouched.
struct FileSyncDirectoryReviewView: View {
    let review: FileSyncDirectoryReview
    let onBack: () -> Void

    var body: some View {
        DirectoryReviewContent(review: review, onBack: onBack).id(review.id)
    }
}

struct FileSyncDirectoryReviewSelection {
    var sort: FileSyncDirectoryReview.Sort = .risk {
        didSet {
            guard oldValue != sort else { return }
            page = 0
            selection = nil
            groupID = nil
            detailPage = 0
        }
    }
    var page = 0 {
        didSet { if page != oldValue { selection = nil } }
    }
    var selection: Int?
    private(set) var groupID: Int?
    var detailPage = 0

    mutating func open(_ id: Int, in review: FileSyncDirectoryReview) {
        guard groupID == nil, review.page(page, sort: sort).rows.contains(where: { $0.id == id }) else { return }
        selection = id
        groupID = id
        detailPage = 0
    }

    mutating func back(onExit: () -> Void) {
        guard let groupID else { onExit(); return }
        selection = groupID
        self.groupID = nil
        detailPage = 0
    }
}

private struct DirectoryReviewContent: View {
    typealias Review = FileSyncDirectoryReview
    let review: Review
    let onBack: () -> Void
    @State private var navigation = FileSyncDirectoryReviewSelection()
    @FocusState private var focusedPage: ListPage?
    @State private var selectedChange: Int?

    private enum ListPage: Hashable {
        case groups(Review.Sort, Int), changes(Int)
    }

    var body: some View {
        AppEditorSheet("核对全部目录", subtitle: "按本次完整预览的首级目录汇总，不受预览筛选影响",
                       width: AppTokens.sheetWide, tool: .fileSync) {
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                if let id = navigation.groupID, let group = review.group(id),
                   let details = review.details(navigation.detailPage, groupID: id) {
                    changes(in: group, page: details)
                } else {
                    directories(review.page(navigation.page, sort: navigation.sort))
                }
                Text("大小只统计已知的源文件，不代表网络传输量。此处仅供核对，无法按目录同步。")
                    .foregroundStyle(.secondary).font(.caption)
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
            .frame(height: 324)
        } footer: {
            Button(navigation.groupID == nil ? "返回预览" : "返回目录", systemImage: "chevron.backward") {
                navigation.back(onExit: onBack)
            }
            .keyboardShortcut(.cancelAction)
        }
        .interactiveDismissDisabled()
    }

    @ViewBuilder private func directories(_ page: Review.Page<Review.Group>) -> some View {
        let listPage = ListPage.groups(navigation.sort, page.index)
        HStack {
            Picker("排序", selection: $navigation.sort) {
                ForEach(Review.Sort.allCases, id: \.self) { sort in Text(sort.rawValue).tag(sort) }
            }
            .fixedSize()
            .help("默认先按删除项数，再按覆盖项数，从多到少排列")
            Spacer(minLength: 0)
            Text("\(review.groupCount) 组 · \(review.changeCount) 项")
                .monospacedDigit().foregroundStyle(.secondary)
            pager(page, index: $navigation.page)
        }
        ScrollViewReader { reader in
            List(page.rows, selection: $navigation.selection) { group in
                Button {
                    navigation.open(group.id, in: review)
                } label: {
                    HStack(spacing: AppTokens.inlineGap) {
                        VStack(alignment: .leading, spacing: 4) {
                            groupTitle(group)
                            counts(group)
                        }
                        Image(systemName: "chevron.forward").foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).tag(group.id)
                .accessibilityHint("查看本组变更明细")
            }
            .listStyle(.inset)
            .focused($focusedPage, equals: listPage)
            .onKeyPress(.return) {
                guard let id = navigation.selection else { return .ignored }
                navigation.open(id, in: review)
                return .handled
            }
            .task {
                if let id = navigation.selection { reader.scrollTo(id) }
                focusedPage = page.rows.isEmpty ? nil : listPage
            }
            .id(listPage)
        }
        .appSurface()
        .overlay {
            if page.rows.isEmpty { Text("未发现需要同步的变更").foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func changes(in group: Review.Group, page: Review.Page<FileSyncPreview.Change>) -> some View {
        groupTitle(group)
        HStack {
            counts(group)
            Spacer(minLength: 0)
            pager(page, index: $navigation.detailPage)
        }
        List(page.rows, selection: $selectedChange) { change in
            let path = Review.display(change.path)
            HStack(alignment: .firstTextBaseline, spacing: AppTokens.inlineGap) {
                Text("#\(change.id + 1)").foregroundStyle(.secondary)
                Text(change.kind.rawValue).foregroundStyle(color(change.kind))
                Text(verbatim: path).lineLimit(2).truncationMode(.middle).help(Text(verbatim: path))
                Spacer(minLength: 0)
                if let bytes = change.bytes {
                    Text(size(bytes)).fixedSize().foregroundStyle(.secondary).help("源文件 \(bytes) 字节")
                }
            }
            .font(.callout).monospacedDigit().accessibilityElement(children: .combine)
        }
        .listStyle(.inset)
        .focused($focusedPage, equals: .changes(page.index))
        .task {
            selectedChange = nil
            focusedPage = .changes(page.index)
        }
        .id(page.index).appSurface()
    }

    private func pager<Row>(_ page: Review.Page<Row>, index: Binding<Int>) -> some View {
        let last = page.pages - 1
        return HStack(spacing: AppTokens.inlineGap) {
            Text("\(page.index + 1)/\(page.pages) 页").font(.callout).monospacedDigit()
            // The keyboard equivalent can retain a previous render's closure.
            // Read the live page binding when advancing repeatedly.
            Button("上一页") { index.wrappedValue = max(0, index.wrappedValue - 1) }
                .disabled(page.index == 0).keyboardShortcut(.pageUp, modifiers: .command)
            Button("下一页") { index.wrappedValue = min(last, index.wrappedValue + 1) }
                .disabled(page.index == last).keyboardShortcut(.pageDown, modifiers: .command)
        }.fixedSize()
    }

    private func groupTitle(_ group: Review.Group) -> some View {
        HStack(spacing: AppTokens.inlineGap) {
            Text("#\(group.id)").foregroundStyle(.secondary)
            Text(verbatim: group.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                .help(Text(verbatim: group.title))
            Spacer(minLength: 0)
            Text("\(group.count) 项").fixedSize()
            if let bytes = group.knownBytes {
                Text("已知 \(group.knownFiles) 个文件 · \(size(bytes))")
                    .foregroundStyle(.secondary).fixedSize().help("已知源文件合计 \(bytes) 字节")
            } else {
                Text("无已知大小").foregroundStyle(.secondary).fixedSize()
            }
        }.monospacedDigit()
    }

    private func counts(_ group: Review.Group) -> some View {
        let counts = group.counts
        return HStack(spacing: AppTokens.rowGap) {
            ForEach([FileSyncPreview.Kind.delete, .replace, .add, .metadata], id: \.self) { kind in
                let count = counts[kind, default: 0]
                Text("\(kind.rawValue) \(count)").foregroundStyle(count == 0 ? Color.secondary : color(kind))
            }
        }.font(.callout).monospacedDigit()
    }

    private func color(_ kind: FileSyncPreview.Kind) -> Color {
        switch kind {
        case .delete: .red
        case .replace: .orange
        case .add, .metadata: .primary
        }
    }

    private func size(_ bytes: Int64) -> String {
        bytes < 1_000 ? "\(bytes) B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
