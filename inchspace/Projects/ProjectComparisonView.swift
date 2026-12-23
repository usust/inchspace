import SwiftUI

struct ProjectComparisonView: View {
    let comparison: ProjectComparison
    let isCurrent: Bool
    let select: (UUID) -> Bool
    let close: () -> Void
    var width: CGFloat = AppTokens.sheetWide
    @State private var filter: ProjectComparison.Filter = .all
    @State private var invalidated = false

    var body: some View {
        let stale = invalidated || !isCurrent
        AppEditorSheet("项目关联对比", subtitle: "只读查看关联资源与启动顺序", width: width, tool: .projects) {
            Group {
                if stale {
                    ContentUnavailableView("项目或资源已变化", systemImage: "exclamationmark.triangle",
                                           description: Text("请关闭并重新打开项目关联对比。"))
                } else if let target = comparison.target {
                    results(target)
                } else {
                    ContentUnavailableView("还需要一个项目", systemImage: "folder.badge.plus",
                                           description: Text("请先新建项目，也可在项目菜单中选择“以此为模板新建…”。"))
                }
            }
            .frame(maxWidth: .infinity).frame(height: 260)
            .padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.rowGap)
        } footer: {
            if !stale, comparison.target != nil {
                Text("共有 \(comparison.count(.shared)) 项，其中 \(comparison.count(.startup)) 项启动设置不同（勾选或顺序）。")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Button("关闭", action: close).keyboardShortcut(.cancelAction)
        }
        .onChange(of: isCurrent) { _, current in if !current { invalidated = true } }
    }

    private func results(_ target: WorkspaceProject) -> some View {
        let rows = comparison.rows.filter { $0.matches(filter) }
        return VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            projects(target)
            ViewThatFits(in: .horizontal) {
                filters.pickerStyle(.segmented).fixedSize()
                filters.pickerStyle(.segmented).controlSize(.small).fixedSize()
                filters.pickerStyle(.menu)
            }
            if rows.isEmpty {
                let empty = comparison.rows.isEmpty
                ContentUnavailableView(empty ? "两个项目都未关联资源" : "没有符合条件的资源", systemImage: "link",
                                       description: Text(empty ? "可在项目设置中关联资源。" : "请选择其他筛选条件。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(rows) { row in resource(row) }
                    .listStyle(.inset).appSurface()
                    .accessibilityLabel("\(filter.rawValue)，共 \(rows.count) 项")
                    .id(filter).id(target.id)
            }
        }
    }

    private func projects(_ target: WorkspaceProject) -> some View {
        let a = comparison.names[comparison.source.id] ?? comparison.source.name
        let b = comparison.names[target.id] ?? target.name
        return HStack(spacing: AppTokens.rowGap) {
            HStack(spacing: AppTokens.inlineGap) {
                Text("A").fontWeight(.semibold)
                Text(verbatim: a).truncationMode(.middle).help(a)
            }.frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine).accessibilityLabel("当前项目 A，\(a)")
            HStack(spacing: AppTokens.inlineGap) {
                Text("B").fontWeight(.semibold)
                Picker("对比项目 B", selection: Binding(get: { target.id }, set: { id in
                    guard !invalidated, id != target.id else { return }
                    if select(id) { filter = .all } else { invalidated = true }
                })) {
                    ForEach(comparison.alternatives) { project in
                        Text(verbatim: comparison.names[project.id] ?? project.name).tag(project.id)
                    }
                }.labelsHidden().pickerStyle(.menu).truncationMode(.middle).help(b)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.lineLimit(1)
    }

    private var filters: some View {
        Picker("筛选关联", selection: $filter) {
            ForEach(ProjectComparison.Filter.allCases, id: \.self) { value in
                Text("\(value.rawValue) \(comparison.count(value))").tag(value)
            }
        }.labelsHidden().monospacedDigit()
    }

    private func resource(_ row: ProjectComparison.Row) -> some View {
        HStack(spacing: AppTokens.rowGap) {
            OverviewToolIcon(row.id.kind.page, size: 28)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: AppTokens.inlineGap) {
                    Text(verbatim: row.title).fontWeight(.medium).truncationMode(.middle).help(row.title)
                    if let qualifier = row.qualifier { Text(qualifier).monospacedDigit().fixedSize() }
                    Text(row.kind).font(.callout).foregroundStyle(.secondary).fixedSize()
                    if let warning = row.warning { AppStatusBadge(warning, severity: .warning).fixedSize() }
                }
                HStack(spacing: AppTokens.cardPadding) {
                    Text("A · \(row.a.title)").frame(minWidth: 92, alignment: .leading)
                    Text("B · \(row.b.title)")
                }.font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Text(row.startupDiffers ? "启动设置不同" : row.scope.rawValue)
                .font(.callout.weight(.medium)).foregroundStyle(row.startupDiffers ? Color.accentColor : .secondary)
                .fixedSize()
        }
        .lineLimit(1).frame(minHeight: AppTokens.minRowHeight)
        .listRowInsets(EdgeInsets(top: 1, leading: AppTokens.inlineGap, bottom: 1, trailing: AppTokens.inlineGap))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 28 + AppTokens.rowGap }
        .accessibilityElement(children: .combine)
    }
}
