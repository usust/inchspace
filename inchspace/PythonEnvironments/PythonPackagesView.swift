import SwiftUI

struct PythonPackagesView: View {
    let environment: PythonEnvironment

    var body: some View {
        PythonPackageSheet(environment: environment)
            .id(environment.id)
            .id(environment.path)
    }
}

private struct PythonPackageSheet: View {
    let environment: PythonEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var session: PythonPackageComparisonSession
    @State private var search = ""
    @State private var showChanges = false
    @State private var refreshID = UUID()
    @State private var refreshPending = false
    @State private var confirmation: BaselineAction?
    @State private var packageSheet: PackageSheet?

    private enum BaselineAction: Identifiable {
        case replace, clear
        var id: Self { self }
    }

    private enum PackageSheet: Identifiable {
        case requirements(id: UUID, snapshot: PythonPackageSnapshot)
        case pins(id: UUID, snapshot: PythonPackageSnapshot)

        var id: UUID {
            switch self {
            case .requirements(let id, _), .pins(let id, _): id
            }
        }

        var snapshot: PythonPackageSnapshot {
            switch self {
            case .requirements(_, let snapshot), .pins(_, let snapshot): snapshot
            }
        }
    }

    init(environment: PythonEnvironment) {
        self.environment = environment
        _session = State(initialValue: PythonPackageComparisonSession(environmentID: environment.id))
    }

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var eligibleSnapshot: PythonPackageSnapshot? {
        guard !refreshPending, !session.loading, session.errorMessage == nil,
              let current = session.current, current.environmentID == environment.id else { return nil }
        return current
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            header
            Text(environment.pythonPath)
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(environment.pythonPath)
            controls
            if let baseline = session.baseline { baselineSummary(baseline) }
            VStack(spacing: AppTokens.rowGap) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text("需要 Python 3.8+。仅列出可见的第三方分发包（含共享的系统包），不包含标准库。只读，不安装或修改依赖。基准仅在本窗口有效。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let current = session.current {
                    let count = "最近成功读取 \(current.packages.count) 个包"
                    ViewThatFits(in: .horizontal) {
                        Text("\(count) · \(timestamp(current))").fixedSize()
                        VStack(alignment: .leading, spacing: 1) {
                            Text(count)
                            Text(timestamp(current))
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                packageActions
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(minWidth: 580, idealWidth: 660, minHeight: 480, idealHeight: 560)
        .disabled(packageSheet != nil)
        .task(id: refreshID) { await refresh() }
        .onDisappear { session.invalidate(); packageSheet = nil }
        .onChange(of: eligibleSnapshot?.id) { _, id in
            if packageSheet?.snapshot.id != id { packageSheet = nil }
        }
        .sheet(item: $packageSheet) { sheet in
            switch sheet {
            case .requirements(_, let snapshot):
                PythonPackageRequirementsView(snapshot: snapshot, environmentName: environment.name)
            case .pins(let presentationID, let snapshot):
                PythonPackagePinsView(snapshot: snapshot, isCurrent: {
                    guard packageSheet?.id == presentationID,
                          let current = eligibleSnapshot else { return false }
                    return current.id == snapshot.id && current.environmentID == environment.id
                })
            }
        }
        .alert(item: $confirmation) { action in
            switch action {
            case .replace:
                Alert(title: Text("替换模块基准？"),
                      message: Text("将用最近成功读取的完整清单替换原基准。现有比较结果会清空，需再次刷新才能比较。"),
                      primaryButton: .default(Text("替换基准")) { setBaseline() },
                      secondaryButton: .cancel(Text("取消")))
            case .clear:
                Alert(title: Text("清空模块基准？"),
                      message: Text("本窗口的基准和比较结果会清空。当前清单和环境中的模块不受影响。"),
                      primaryButton: .destructive(Text("清空基准")) {
                          session.clearBaseline()
                          showChanges = false
                      }, secondaryButton: .cancel(Text("取消")))
            }
        }
    }

    @ViewBuilder private var packageActions: some View {
        let enabled = eligibleSnapshot != nil
        Button("核对清单…", systemImage: "checklist") {
            guard packageSheet == nil, let snapshot = eligibleSnapshot else { return }
            packageSheet = .requirements(id: UUID(), snapshot: snapshot)
        }
        .disabled(!enabled).fixedSize()
        .help("粘贴 name==version 清单，与最近一次成功读取的完整模块清单核对")
        ViewThatFits(in: .horizontal) {
            pinsButton.fixedSize()
            Menu("更多清单操作", systemImage: "ellipsis.circle") { pinsButton }
        }
        .disabled(!enabled)
        .help("根据最近一次成功读取的完整模块清单生成 name==version 文本")
    }

    private var pinsButton: some View {
        Button("生成固定版本清单…", systemImage: "doc.badge.plus") {
            guard packageSheet == nil, let snapshot = eligibleSnapshot else { return }
            packageSheet = .pins(id: UUID(), snapshot: snapshot)
        }
    }

    private var header: some View {
        HStack(spacing: AppTokens.inlineGap) {
            AppFeatureTitle("已安装模块", subtitle: environment.name, subtitleLineLimit: 1)
                .help(environment.name)
            Spacer(minLength: 4)
            Button(session.baseline == nil ? "设置为基准" : "更新基准", systemImage: "bookmark") {
                if session.baseline == nil { setBaseline() } else { confirmation = .replace }
            }
            .disabled(!session.canUpdateBaseline).fixedSize()
            .help("以最近一次成功读取的完整清单作为基准，包含搜索未显示的模块")
            Button("刷新", systemImage: "arrow.clockwise", action: requestRefresh)
                .disabled(session.loading || refreshPending).fixedSize().keyboardShortcut("r")
                .help("重新读取当前环境的模块")
        }
    }

    private var controls: some View {
        HStack(spacing: AppTokens.inlineGap) {
            LocalToolSearchField(prompt: showChanges ? "搜索新旧名称或版本" : "搜索模块名称或版本",
                                 text: $search, findTitle: "搜索已安装模块")
            Spacer(minLength: 0)
            Picker("查看范围", selection: $showChanges) {
                Text("全部模块").tag(false)
                Text("变化").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
        }
    }

    private func timestamp(_ snapshot: PythonPackageSnapshot) -> String {
        snapshot.fetchedAt.formatted(date: .abbreviated, time: .standard)
    }

    private func baselineSummary(_ baseline: PythonPackageSnapshot) -> some View {
        HStack {
            Label("基准 \(baseline.packages.count) 个包 · \(timestamp(baseline))", systemImage: "bookmark.fill")
                .font(.callout).monospacedDigit()
            Spacer()
            Button("清空基准") { confirmation = .clear }
                .controlSize(.small).disabled(session.loading)
        }
    }

    @ViewBuilder private var content: some View {
        if session.loading {
            VStack(spacing: 12) {
                ProgressView()
                Text(session.current == nil ? "正在读取当前环境的模块…" : "正在刷新模块清单…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let current = session.current {
            if let error = session.errorMessage {
                Label("刷新失败，仍显示上次成功读取的清单。\(error)", systemImage: "exclamationmark.triangle")
                    .font(.callout).lineLimit(2).textSelection(.enabled).help(error)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if showChanges {
                changes
            } else {
                packageTable(current.packages)
            }
        } else if let error = session.errorMessage {
            ContentUnavailableView {
                Label("无法读取模块", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error).lineLimit(4).textSelection(.enabled).help(error)
            } actions: {
                Button("重试", action: requestRefresh)
            }
        } else {
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func packageTable(_ packages: [PythonPackageSnapshot.Module]) -> some View {
        let term = query
        let filtered = term.isEmpty ? packages : packages.filter { $0.matches(term) }
        if !term.isEmpty {
            countLabel("显示 \(filtered.count) / \(packages.count) 个包")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if packages.isEmpty {
            ContentUnavailableView("尚未安装第三方包", systemImage: "shippingbox",
                                   description: Text("成功读取的空清单也可以设为基准。"))
        } else if filtered.isEmpty {
            noMatches
        } else {
            Table(filtered) {
                TableColumn("模块 / 分发包") { Text($0.name).lineLimit(1).help($0.name) }
                TableColumn("版本") { Text($0.version).lineLimit(1).help($0.version) }
                    .width(min: 100, ideal: 140, max: 200)
            }
            .appTable()
        }
    }

    @ViewBuilder private var changes: some View {
        if let comparison = session.comparison {
            let term = query
            let rows = term.isEmpty ? comparison.rows : comparison.rows.filter { $0.matches(term) }
            HStack {
                countLabel("新增 \(comparison.count(.added)) · 移除 \(comparison.count(.removed)) · 版本变化 \(comparison.count(.versionChanged)) · 名称冲突 \(comparison.count(.conflict)) 组")
                Spacer()
                if !term.isEmpty { countLabel("显示 \(rows.count) / \(comparison.rows.count) 项") }
            }
            if comparison.rows.isEmpty {
                ContentUnavailableView("没有变化", systemImage: "checkmark.circle",
                                       description: Text("按规范化名称比较，两次读取的模块和版本一致。"))
            } else if rows.isEmpty {
                noMatches
            } else {
                List(rows) { row in changeRow(row) }.listStyle(.inset).appSurface()
            }
        } else if session.baseline != nil {
            ContentUnavailableView("已设置基准", systemImage: "bookmark.fill",
                                   description: Text("再次刷新模块清单后，即可查看变化。"))
        } else {
            ContentUnavailableView("请先设置基准", systemImage: "bookmark",
                                   description: Text("设置基准后再次刷新，即可查看新增、移除、版本变化和名称冲突。"))
        }
    }

    private var noMatches: some View {
        ContentUnavailableView("没有匹配的模块", systemImage: "magnifyingglass",
                               description: Text("请尝试其他名称或版本。"))
    }

    private func countLabel(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).monospacedDigit()
    }

    private func changeRow(_ row: PythonPackageComparison.Row) -> some View {
        HStack(alignment: .top, spacing: AppTokens.inlineGap) {
            AppStatusBadge(row.kind.rawValue, severity: severity(row.kind)).fixedSize()
            VStack(alignment: .leading, spacing: 4) {
                if row.kind == .conflict {
                    Text("规范化名称 \(row.key)").font(.callout.weight(.medium))
                }
                detail("基准", modules: row.before)
                detail("当前", modules: row.after)
            }
            .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }

    private func detail(_ label: String, modules: [PythonPackageSnapshot.Module]) -> some View {
        ForEach(modules) { module in
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(module.name).lineLimit(2).help(module.name)
                Text(module.version.isEmpty ? "版本未知" : module.version)
                    .font(.callout.monospaced()).lineLimit(2).help(module.version)
            }
        }
    }

    private func severity(_ kind: PythonPackageComparison.Kind) -> AppSeverity {
        switch kind {
        case .added: .success
        case .removed: .warning
        case .versionChanged: .info
        case .conflict: .error
        }
    }

    private func setBaseline() {
        if session.updateBaseline() { showChanges = true }
    }

    private func requestRefresh() {
        guard packageSheet == nil else { return }
        refreshPending = true
        refreshID = UUID()
    }

    private func refresh() async {
        let token = session.beginLoad()
        refreshPending = false
        do {
            let result = try await PythonEnvironmentService.installedPackages(environment)
            session.accept(result, token: token)
        } catch is CancellationError {
            session.fail("读取已取消。", token: token)
        } catch {
            session.fail(error.localizedDescription, token: token)
        }
    }
}
