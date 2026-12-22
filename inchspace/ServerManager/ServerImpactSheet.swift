import SwiftUI

struct ServerImpactReview: Identifiable {
    enum Action { case inspect, delete, change(Server) }
    let id = UUID()
    let targets: [Server]
    let action: Action

    /// A retry must first obtain a new review, using only failed IDs and the current library.
    /// Skipped or cancelled items were never approved for another attempt.
    static func delete(_ targets: [Server], manager: ServerManager, batch: AppBatchOperation<String>,
                       review: @escaping (ServerImpactReview) -> Void, completed: @escaping (Set<String>) -> Void) {
        let byID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id.uuidString, $0) })
        var failed: Set<UUID> = []
        batch.run(ids: targets.map { $0.id.uuidString }, title: "删除服务器", operation: { id in
            guard let server = byID[id] else { return }
            do {
                guard let current = manager.servers.first(where: { $0.id == server.id }) else {
                    throw AppBatchSkip("\(server.name) · 服务器已移除")
                }
                guard current == server else { throw ServerPresentedError("\(server.name) · 服务器已变更，请重新核对后重试。") }
                try await manager.apply(.delete, to: current)
            } catch {
                if !(error is AppBatchSkip) { failed.insert(server.id) }
                throw error
            }
        }, completion: { [weak batch, weak manager] succeeded in
            completed(succeeded)
            guard let batch, batch.canRetry else { return }
            batch.setRetryAction { [weak batch, weak manager, failed] in
                let latest = manager?.servers.filter { failed.contains($0.id) } ?? []
                guard !latest.isEmpty else { batch?.dismiss(); return }
                review(ServerImpactReview(targets: latest, action: .delete))
            }
        })
    }

    var title: String {
        switch action {
        case .inspect: "服务器关联"
        case .delete: "删除 \(targets.count) 台服务器？"
        case .change: "更改服务器连接目标？"
        }
    }

    func routeDescription(in servers: [Server]) -> String {
        func endpoint(_ server: Server) -> String {
            guard let jump = server.jumpHostID else { return server.endpoint }
            let name = servers.first { $0.id == jump }?.name ?? "已移除的跳板机"
            return "\(server.endpoint)（经由 \(name)）"
        }
        if case .change(let draft) = action, let original = targets.first {
            return "\(endpoint(original)) → \(endpoint(draft))"
        }
        return targets.map { "\($0.name) · \(endpoint($0))" }.joined(separator: "\n")
    }
}

struct ServerImpactSheet: View {
    let review: ServerImpactReview
    let servers: [Server]
    let dependencies: ServerDependencies
    var locate: ((ServerImpactItem.Location) -> Void)?
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var changed = false
    @State private var impact: ServerChangeImpact
    private enum Check { case initial, ready, confirming }
    @State private var check = Check.initial

    init(review: ServerImpactReview, servers: [Server], dependencies: ServerDependencies,
         locate: ((ServerImpactItem.Location) -> Void)? = nil, confirm: @escaping () -> Void) {
        self.review = review
        self.servers = servers
        self.dependencies = dependencies
        self.locate = locate
        self.confirm = confirm
        _impact = State(initialValue: dependencies.impact(of: review.targets, in: servers))
    }

    private var warning: String {
        switch review.action {
        case .inspect: impact.syncUnavailable ? "无法读取同步任务，请先核对任务配置。" : ""
        case .delete: impact.warning(deleting: true)
        case .change: impact.warning(deleting: false)
        }
    }

    var body: some View {
        let rows = impact.filtered(by: query)
        let routes = review.routeDescription(in: servers)
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            AppFeatureTitle(review.title, tool: .servers)
            ScrollView {
                Text(routes).textSelection(.enabled).font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: review.targets.count > 1 ? 55 : 36)
            if !warning.isEmpty {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            }
            if check != .ready {
                ProgressView("正在核对关联编辑…").controlSize(.small)
            } else if changed {
                Text("关联项已有变化，清单已更新。请重新核对后再确认。")
                    .font(.callout.weight(.medium)).foregroundStyle(.orange)
            }
            if impact.items.isEmpty {
                Text(impact.syncUnavailable ? "暂无其他可显示的关联项" : "暂无关联项")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    LocalToolSearchField(prompt: "搜索名称、状态或路径", text: $query, onCancel: { query = "" })
                    Spacer()
                    Text(query.isEmpty ? "共 \(rows.count) 项" : "匹配 \(rows.count) 项，共 \(impact.items.count) 项")
                        .font(.callout).foregroundStyle(.secondary)
                    AppCopyButton("复制全部关联项") { impact.items.map(\.text).joined(separator: "\n\n") }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                        ForEach(rows.enumerated(), id: \.element.id) { index, item in
                            if index == 0 || rows[index - 1].id.group != item.id.group {
                                Text(item.id.group).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                                    .accessibilityAddTraits(.isHeader).padding(.top, 4)
                            }
                            itemRow(item)
                            if index + 1 < rows.count { Divider() }
                        }
                    }
                    .padding(AppTokens.rowGap)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .appSurface()
                .overlay {
                    if rows.isEmpty {
                        VStack {
                            Text("没有匹配的关联项").foregroundStyle(.secondary)
                            Button("清除搜索") { query = "" }.buttonStyle(.link)
                        }
                    }
                }
            }
            HStack(spacing: AppTokens.rowGap) {
                switch review.action {
                case .inspect:
                    Text("定位仅打开已有对象。无法定位时可展开查看详情。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                case .delete:
                    Text("定位会取消删除。筛选不改变删除范围。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("删除服务器", role: .destructive) { check = .confirming }.disabled(check != .ready)
                case .change:
                    Text("展开可核对详情。继续编辑会保留草稿。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("继续编辑") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("确认更改目标") { check = .confirming }.buttonStyle(.borderedProminent).disabled(check != .ready)
                }
            }
        }
        .padding(AppTokens.compactMargin)
        .frame(width: AppTokens.sheetWide, height: 490)
        .disabled(check == .confirming)
        .interactiveDismissDisabled(check == .confirming)
        .task(id: check) {
            let phase = check
            guard phase != .ready else { return }
            let latest = await dependencies.checkedImpact(of: review.targets, in: servers)
            guard !Task.isCancelled, check == phase else { return }
            if phase == .confirming && latest == impact { confirm(); return }
            if phase == .confirming { changed = true; query = "" }
            impact = latest
            check = .ready
        }
    }

    private func itemRow(_ item: ServerImpactItem) -> some View {
        DisclosureGroup {
            HStack(alignment: .top) {
                Text(item.detail).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                AppCopyButton("复制这项关联") { item.text }.labelStyle(.iconOnly).buttonStyle(.borderless)
            }.padding(.vertical, 4)
        } label: {
            HStack {
                Text(item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(item.name)
                Spacer(minLength: 4)
                Text(item.status).font(.callout).foregroundStyle(.secondary).lineLimit(1).help(item.status)
                if let locate, item.canLocate {
                    Button("定位") { locate(item.id) }.buttonStyle(.borderless)
                        .accessibilityLabel("定位\(item.name)").help("查看\(item.name)，不会执行操作")
                }
            }
            .frame(minHeight: 24)
        }
    }

}
