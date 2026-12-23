import SwiftUI

private nonisolated struct UsageSearch: Hashable, Sendable {
    enum Filter: String, CaseIterable, Sendable {
        case all = "全部", shared = "共用", startup = "含启动项", review = "需核对"
    }

    var filter = Filter.all
    var query = ""

    @concurrent func matches(in report: ProjectResourceUsage) async throws -> [ProjectResourceUsage.Row] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if filter == .all && term.isEmpty { return report.rows }
        return try report.rows.filter { row in
            try Task.checkCancellation()
            switch filter {
            case .shared where row.links.count < 2, .startup where row.startupCount == 0,
                 .review where row.status == .listed: return false
            default: break
            }
            if term.isEmpty || row.title.localizedStandardContains(term) { return true }
            return try row.links.contains { link in
                try Task.checkCancellation()
                return link.name.localizedStandardContains(term)
            }
        }
    }
}

struct ProjectResourceUsageView: View {
    let report: ProjectResourceUsage
    let onClose: () -> Void

    @State private var search = UsageSearch()
    @State private var result: (search: UsageSearch, rows: [ProjectResourceUsage.Row])?
    @State private var page = 0
    @State private var selection: ProjectReference?
    @State private var detail: ProjectResourceUsage.Row?
    @State private var projectPage = 0

    private static let pageSize = 100

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            if let detail {
                projects(for: detail)
            } else {
                resources
            }
        }
        .padding(AppTokens.compactMargin)
        .frame(width: 540, height: 460)
        .searchSheetEscape(perform: escape)
        .task(id: search) { [search] in
            guard let rows = try? await search.matches(in: report), !Task.isCancelled, search == self.search else { return }
            page = 0
            selection = rows.first?.id
            result = (search, rows)
        }
    }

    private func escape() {
        if detail != nil { detail = nil }
        else if !search.query.isEmpty { search.query = "" }
        else { onClose() }
    }

    private var summary: String {
        "\(report.projectCount) 个项目 · \(report.rows.count) 项资源 · \(report.associationCount) 处关联 · \(report.startupCount) 个启动项"
    }

    @ViewBuilder private var resources: some View {
        let rows = result?.search == search ? result?.rows : nil
        let visible = visibleRows
        let selected = visible.first { $0.id == selection }
        AppFeatureTitle("项目资源引用", subtitle: summary, tool: .projects)
        HStack(spacing: AppTokens.inlineGap) {
            LocalToolSearchField(prompt: "搜索资源名或项目名", text: $search.query, findTitle: "搜索项目资源引用",
                                 onCancel: escape, onSubmit: { openSelected() }, onMove: { move($0) }, literalInput: true)
            Picker("资源范围", selection: $search.filter) {
                ForEach(UsageSearch.Filter.allCases, id: \.self) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        if let rows {
            if rows.isEmpty {
                if report.rows.isEmpty {
                    ContentUnavailableView("还没有关联资源", systemImage: "link",
                                           description: Text("可在项目设置中添加关联资源。"))
                } else {
                    ContentUnavailableView {
                        Label("没有匹配的资源", systemImage: "magnifyingglass")
                    } actions: {
                        Button("清除筛选") { search = UsageSearch() }
                    }
                }
            } else {
                ScrollViewReader { proxy in
                    List(visible, selection: $selection) { row in
                        resourceLabel(row)
                            .tag(row.id).id(row.id)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { selection = row.id; openSelected() }
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 28 + AppTokens.rowGap }
                            .accessibilityHint("回车查看引用此资源的项目")
                    }
                    .listStyle(.inset).appSurface().id(page).id(search)
                    .accessibilityLabel("资源引用列表")
                    .onKeyPress(.return) { openSelected(); return .handled }
                    .onChange(of: selection, initial: true) { _, id in if let id { proxy.scrollTo(id) } }
                }
            }
        } else {
            ProgressView("正在筛选…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        Text("仅统计直接关联。网站收藏和自动命名的对话使用通用名称，部分名称已隐藏。同名项按首次出现顺序编号。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack(spacing: AppTokens.inlineGap) {
            if let rows {
                Text("匹配 \(rows.count) 项").font(.callout).monospacedDigit().foregroundStyle(.secondary)
                pagination(count: rows.count, page: $page)
                    .onChange(of: page) { _, number in
                        if result?.search == search { selection = rows.dropFirst(number * Self.pageSize).first?.id }
                    }
            }
            Spacer(minLength: 0)
            Button("关闭", action: onClose)
            Button("查看项目", action: openSelected).disabled(selected == nil)
                .help("查看所有直接引用此资源的项目和启动顺序（回车）")
        }
    }

    private var visibleRows: ArraySlice<ProjectResourceUsage.Row> {
        guard let result, result.search == search else { return [] }
        return result.rows.dropFirst(page * Self.pageSize).prefix(Self.pageSize)
    }

    private func move(_ delta: Int) -> Bool {
        let rows = visibleRows
        guard !rows.isEmpty else { return false }
        let current = rows.firstIndex { $0.id == selection } ?? rows.startIndex
        selection = rows[min(rows.endIndex - 1, max(rows.startIndex, current + delta))].id
        return true
    }

    private func openSelected() {
        guard detail == nil, let row = visibleRows.first(where: { $0.id == selection }) else { return }
        projectPage = 0
        detail = row
    }

    private func resourceLabel(_ row: ProjectResourceUsage.Row) -> some View {
        HStack(spacing: AppTokens.rowGap) {
            OverviewToolIcon(row.id.kind.page, size: 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: AppTokens.inlineGap) {
                    Text(verbatim: row.title).fontWeight(.medium).truncationMode(.middle).help(row.title)
                    if let number = row.qualifier { Text(number).monospacedDigit().fixedSize() }
                    Text(row.kindName).font(.callout).foregroundStyle(.secondary).fixedSize()
                }
                Text("\(row.links.count) 个项目引用 · \(row.startupCount) 个项目设为启动项")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if row.status == .listed {
                Text(row.statusName).font(.callout).foregroundStyle(.secondary).fixedSize()
            } else {
                AppStatusBadge(row.statusName, severity: .warning).fixedSize()
            }
        }
        .lineLimit(1).frame(minHeight: AppTokens.minRowHeight)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func projects(for row: ProjectResourceUsage.Row) -> some View {
        let links = row.links.dropFirst(projectPage * Self.pageSize).prefix(Self.pageSize)
        AppFeatureTitle("引用此资源的项目", subtitle: "按项目原顺序列出全部引用，启动序号包含需核对的关联。", tool: .projects)
        resourceLabel(row).padding(AppTokens.rowGap).appSurface()
        List(links) { link in
            HStack {
                Text(verbatim: link.name).lineLimit(1).truncationMode(.middle).help(link.name)
                Spacer(minLength: AppTokens.inlineGap)
                Text("资源位置 \(link.position)").font(.callout).foregroundStyle(.secondary).fixedSize()
                if let number = link.startupNumber {
                    Text("第 \(number) 个启动项").font(.callout.weight(.medium)).fixedSize()
                } else {
                    Text(row.id.launchable ? "未勾选" : "不支持启动").font(.callout).foregroundStyle(.secondary).fixedSize()
                }
            }
            .monospacedDigit().frame(minHeight: AppTokens.minRowHeight)
            .accessibilityElement(children: .combine)
        }
        .id(projectPage).listStyle(.inset).appSurface().accessibilityLabel("关联项目列表")
        HStack(spacing: AppTokens.inlineGap) {
            pagination(count: row.links.count, page: $projectPage)
            Spacer(minLength: 0)
            Button("返回资源列表", systemImage: "chevron.backward") { detail = nil }
        }
    }

    @ViewBuilder private func pagination(count: Int, page: Binding<Int>) -> some View {
        let pages = (count + Self.pageSize - 1) / Self.pageSize
        if pages > 1 {
            Button("上一页") { if page.wrappedValue > 0 { page.wrappedValue -= 1 } }
                .disabled(page.wrappedValue == 0).keyboardShortcut(.pageUp, modifiers: .command)
            Text("\(page.wrappedValue + 1)/\(pages) 页").font(.callout).monospacedDigit()
            Button("下一页") { if page.wrappedValue + 1 < pages { page.wrappedValue += 1 } }
                .disabled(page.wrappedValue + 1 >= pages).keyboardShortcut(.pageDown, modifiers: .command)
        }
    }
}

private extension ProjectResourceUsage.Row {
    var kindName: String {
        switch id.kind {
        case .shortcut: "启动台收藏"
        case .task: "命令任务"
        default: id.kind.page.title
        }
    }

    var statusName: String {
        switch status {
        case .listed: "已列出"
        case .unknown: "来源不可用"
        case .unlisted: "当前清单未列出"
        case .relocate: "需重新定位"
        case .duplicate: "标识重复，无法确认"
        }
    }
}
