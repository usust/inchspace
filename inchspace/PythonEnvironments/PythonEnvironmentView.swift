import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PythonEnvironmentView: WorkspacePage {
    @ObservedObject var store: PythonEnvironmentStore
    @ObservedObject var runner: RunnerStore
    @ObservedObject var projects: ProjectStore
    let terminalManager: TerminalManager
    @Environment(\.isEnabled) private var enabled
    @SceneSelection<UUID>("python.selection") private var selection
    @FocusState private var listFocused: Bool
    @StateObject private var batch = AppBatchOperation<UUID>()
    @SceneStorage("python.inspector") private var showsInspector = true
    @State private var compactDetail = false
    @State private var compact = false
    @State private var searchRequest = 0
    @SceneStorage("python.search") private var search = ""
    @State private var editor: PythonEnvironmentEditorMode?
    @State private var packagesEnvironment: PythonEnvironment?
    @State private var scriptEnvironment: PythonEnvironment?
    @State private var review: PythonEnvironmentReview?
    @State private var discovered: [PythonEnvironment] = []
    @State private var showsDiscovery = false
    @State private var discovering = false
    @State private var opening = false
    @State private var notice: String?
    @State private var errorMessage: String?
    @State private var summary: PythonSelectionSummary?

    private var filtered: [PythonEnvironment] {
        store.environments.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.path.localizedCaseInsensitiveContains(search)
        }
    }

    private var selectedRows: [PythonEnvironment] {
        let ids = selection
        return filtered.filter { ids.contains($0.id) }
    }
    private var selected: PythonEnvironment? { selection.count == 1 ? selectedRows.first : nil }
    private var hasPresentation: Bool {
        review != nil || editor != nil || packagesEnvironment != nil || scriptEnvironment != nil || showsDiscovery
    }
    private var busy: Bool { batch.running || opening || discovering }

    var pageContent: some View {
        AppPage(.browser) { environmentBrowser }
        .appWindowToolbar(.pythonEnvironments, subtitle: "项目虚拟环境与解释器") {
            Button("检查器", systemImage: "sidebar.right", action: toggleInspector)
            PythonEnvironmentActions(discovering: discovering, onDiscover: discover,
                                     onAdd: { editor = .add }, onCreate: { editor = .create })
        }
        .appCommands {
            if !selectedRows.isEmpty && !hasPresentation {
                AppCommand("在内置终端打开 \(selection.count) 个环境") { launch(selectedRows, target: .builtIn) }
                AppCommand("在系统终端打开 \(selection.count) 个环境") { launch(selectedRows, target: .system) }
                AppCommand("复制 \(selection.count) 条激活命令", key: "d") { copyActivations(selectedRows) }
                if !busy {
                    AppCommand("查看环境关联…") { presentImpact(selectedRows, .inspect) }
                    AppCommand("移除 \(selection.count) 个环境登记…") { presentImpact(selectedRows, .remove) }
                }
            }
            if !hasPresentation {
                AppCommand("新建环境", key: "n", action: { editor = .create })
                AppCommand("搜索环境", key: "f", action: { compactDetail = false; searchRequest += 1 })
                AppCommand("添加已有环境", action: { editor = .add })
                if !discovering { AppCommand("扫描文件夹", action: discover) }
                AppCommand("显示或隐藏检查器", key: "i", modifiers: [.command, .option], action: toggleInspector)
            }
        }
        .preference(key: WorkspaceEditorPresented.self, value: hasPresentation)
        .onChange(of: store.environments.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .onChange(of: store.requestedEnvironment, initial: true) { _, id in
            guard let id else { return }
            store.requestedEnvironment = nil
            guard store.environments.contains(where: { $0.id == id }) else { return }
            search = ""
            selection = [id]
            showsInspector = true
            compactDetail = compact
        }
        .sheet(item: $editor) { mode in
            PythonEnvironmentEditor(mode: mode) { environment in
                try store.save(environment)
                selection = [environment.id]
                if case .create = mode { store.notifyPythonCreated(environment, sink: .shared) }
            }
        }
        .sheet(item: $packagesEnvironment) { PythonPackagesView(environment: $0) }
        .sheet(item: $scriptEnvironment) { environment in
            PythonScriptSheet(environment: environment) { command, target in
                open(environment, target: target, scriptCommand: command)
            }
        }
        .sheet(isPresented: $showsDiscovery) {
            PythonDiscoverySheet(environments: discovered, existing: store.environments) { environment in
                try store.save(environment)
                selection = [environment.id]
            }
        }
        .alert("操作未完成", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .sheet(item: $review) { request in
            PythonEnvironmentImpactView(review: request, close: {
                if review?.id == request.id { review = nil }
            }, confirm: { acknowledged in remove(request, acknowledged: acknowledged) })
        }
        .onChange(of: reviewIsCurrent) { _, current in if !current { expireReview() } }
        .onDisappear { review = nil }
    }

    private var reviewIsCurrent: Bool {
        guard let review else { return true }
        return enabled && !busy && review.matches(selection: selection, visible: Set(filtered.map(\.id))) &&
            review.impact.isCurrent(ids: review.impact.ids, store: store, runner: runner, projects: projects)
    }

    private func expireReview() {
        review = nil
        notice = "环境、选择或关联已变化，请重新核对。"
    }

    private func presentImpact(_ rows: [PythonEnvironment], _ purpose: PythonEnvironmentReview.Purpose,
                               contextIDs: Set<UUID>? = nil) {
        guard enabled, !busy, !hasPresentation else { return }
        let ids = contextIDs ?? selection
        guard !ids.isEmpty, ids == Set(rows.map(\.id)), filtered.filter({ ids.contains($0.id) }) == rows,
              let impact = PythonEnvironmentImpact(ids: ids, store: store, runner: runner, projects: projects) else {
            expireReview()
            return
        }
        notice = nil
        review = PythonEnvironmentReview(impact: impact, purpose: purpose, fromContextMenu: contextIDs != nil)
    }

    private func remove(_ request: PythonEnvironmentReview, acknowledged: Bool) {
        guard review?.id == request.id, request.canConfirm(acknowledged: acknowledged) else { return }
        guard enabled, !busy, request.matches(selection: selection, visible: Set(filtered.map(\.id))) else {
            expireReview()
            return
        }
        // Consume the approval before writing. A failure must start a fresh review.
        review = nil
        batch.dismiss()
        do {
            let ids = request.impact.ids
            try request.impact.remove(ids: ids, store: store, runner: runner, projects: projects,
                                      acknowledgingUnknown: acknowledged)
            selection.subtract(ids)
            notice = "已移除 \(ids.count) 条登记，环境目录与已安装模块已保留。"
        } catch {
            // Persistence errors are already visible in the store's banner.
            if store.errorMessage == nil { notice = error.localizedDescription }
        }
    }

    private var environmentBrowser: some View {
        VStack(spacing: 0) {
            if let message = store.errorMessage { AppBanner(message, severity: .error) }
            if let notice { AppBanner(notice, severity: .info) }
            GeometryReader { geometry in
                let narrow = geometry.size.width < AppTokens.compactWidth
                Group {
                    if store.environments.isEmpty {
                        emptyState
                    } else if narrow {
                        NavigationStack {
                            environmentList.navigationDestination(isPresented: $compactDetail) { environmentDetail }
                        }
                    } else if showsInspector {
                        AppSplit(storageKey: "python.listWidth", ideal: 320, minLeading: 240, minTrailing: 420) { environmentList } trailing: { environmentDetail }
                    } else { environmentList }
                }.onChange(of: narrow, initial: true) { _, value in compact = value; if !value { compactDetail = false } }
            }
            AppBatchFeedback(operation: batch)
            if !selection.isEmpty {
                AppBatchBar(count: selection.count, clear: { selection.removeAll() }) {
                    if let selected {
                        Button("打开终端") { open(selected, target: selected.terminalTarget) }
                            .disabled(opening)
                    } else {
                        Button("在内置终端打开") { launch(selectedRows, target: .builtIn) }
                    }
                    Menu("更多") { environmentActions(selectedRows) }
                }.disabled(batch.running)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: AppTokens.cardPadding) {
            OverviewToolIcon(.pythonEnvironments, size: 62)
            VStack(spacing: AppTokens.inlineGap) {
                Text("尚无 Python 环境").font(AppTokens.pageTitle).accessibilityAddTraits(.isHeader)
                Text("添加已有虚拟环境，或在项目文件夹中查找环境。")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            HStack(spacing: AppTokens.rowGap) {
                Button("添加已有环境", systemImage: "folder.badge.plus") { editor = .add }
                    .buttonStyle(WorkspacePrimaryButtonStyle())
                Button("扫描文件夹…", systemImage: "magnifyingglass", action: discover)
                    .buttonStyle(WorkspaceOutlineButtonStyle()).disabled(discovering)
            }
            .controlSize(.large)
        }
        .padding(AppTokens.compactMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toggleInspector() { if compact { compactDetail.toggle() } else { showsInspector.toggle() } }

    @ViewBuilder
    private var environmentDetail: some View {
        if let selected {
            PythonEnvironmentDetailView(
                environment: selected,
                opening: opening,
                onOpen: { open(selected, target: $0) },
                onCopy: { copyActivation(selected) },
                onEdit: { editor = .edit(selected) },
                onPackages: { packagesEnvironment = selected },
                onScript: { scriptEnvironment = selected },
                onReview: { presentImpact([selected], .inspect) },
                onRemove: { presentImpact([selected], .remove) }
            )
            .id("\(selected.id)-\(selected.path)-\(selected.workingDirectory)")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if selection.count > 1 {
            let rows = selectedRows
            Form {
                Section("已选择 \(rows.count) 个环境") {
                    Button("在内置终端打开", systemImage: "terminal") { launch(rows, target: .builtIn) }.disabled(batch.running || opening)
                    Button("复制激活命令", systemImage: "doc.on.doc") { copyActivations(rows) }
                    Button("查看环境关联…", systemImage: "point.3.connected.trianglepath.dotted") {
                        presentImpact(rows, .inspect)
                    }.disabled(busy)
                }
                Section("环境配置中的 Python 版本") {
                    if let summary {
                        ForEach(summary.versions.keys.sorted(), id: \.self) { version in
                            LabeledContent("Python \(version)", value: "\(summary.versions[version, default: 0]) 个")
                        }
                        if summary.missingVersion > 0 { LabeledContent("未标明版本", value: "\(summary.missingVersion) 个") }
                        if !summary.issues.isEmpty {
                            AppStatusBadge("\(summary.issues.count) 个环境需要检查", severity: .warning)
                            Text(summary.issues.joined(separator: "、")).font(.callout).foregroundStyle(.secondary)
                        }
                    } else { ProgressView("正在读取环境配置…").controlSize(.small) }
                }
            }.formStyle(.grouped)
            .task(id: rows) {
                summary = nil
                let worker = Task.detached(priority: .utility) { try PythonSelectionSummary(rows) }
                let result = try? await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                if !Task.isCancelled { summary = result }
            }
        } else {
            AppEmptyState("请选择环境", symbol: "terminal", description: "查看环境信息，或打开已激活的终端。")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var environmentList: some View {
        VStack(spacing: 0) {
            LocalToolSearchField(prompt: "搜索名称或路径", text: $search, focusRequest: searchRequest).padding(AppTokens.rowGap)
            List(selection: $selection) {
                ForEach(filtered) { environment in
                    VStack(alignment: .leading, spacing: 4) {
                        Label(environment.name, systemImage: "terminal").font(.headline)
                        Text(environment.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    .padding(.vertical, 8).tag(environment.id)
                }
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: UUID.self) { ids in
                let rows = filtered.filter { ids.contains($0.id) }
                if rows.count == 1, let environment = rows.first {
                    Button("查看环境") { inspect(ids) }
                    Button("打开终端") { open(environment, target: environment.terminalTarget) }
                    Button("编辑环境") { editor = .edit(environment) }
                }
                if !rows.isEmpty { environmentActions(rows, contextIDs: ids) }
                else {
                    Button("全选可见环境") { selection = Set(filtered.map(\.id)) }
                    Button("新建环境") { editor = .create }
                    Button("扫描文件夹…", action: discover)
                }
            } primaryAction: { ids in inspect(ids) }
            .focused($listFocused)
            .onChange(of: batch.result) { _, result in if result != nil { listFocused = true } }
            .appSelection($selection, visible: filtered.map(\.id), enabled: !hasPresentation)
            .onKeyPress(.return) { guard !selection.isEmpty else { return .ignored }; inspect(selection); return .handled }
            .onDeleteCommand { if !selectedRows.isEmpty { presentImpact(selectedRows, .remove) } }
            .overlay {
                if filtered.isEmpty {
                    AppEmptyState("没有匹配的环境", symbol: "magnifyingglass", description: "更改环境名称或路径关键词。", actionTitle: "清除搜索", action: { search = "" })
                }
            }
        }
    }

    @ViewBuilder private func environmentActions(_ rows: [PythonEnvironment], contextIDs: Set<UUID>? = nil) -> some View {
        Button("在内置终端打开 \(rows.count) 个环境") { launch(rows, target: .builtIn) }
        Button("在系统终端打开 \(rows.count) 个环境") { launch(rows, target: .system) }
        Button("复制 \(rows.count) 条激活命令") { copyActivations(rows) }
        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting(rows.map { URL(fileURLWithPath: $0.path) }) }
        Divider()
        Button("查看环境关联…") { presentImpact(rows, .inspect, contextIDs: contextIDs) }.disabled(busy)
        Button("移除 \(rows.count) 个登记…", role: .destructive) {
            presentImpact(rows, .remove, contextIDs: contextIDs)
        }.disabled(busy)
    }

    private func inspect(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        selection = ids
        if compact { compactDetail = true } else { showsInspector = true }
    }

    private func launch(_ rows: [PythonEnvironment], target: PythonTerminalTarget) {
        guard !batch.running, !opening else { return }
        if rows.count == 1, let row = rows.first {
            open(row, target: target)
            return
        }
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        batch.run(ids: rows.map(\.id), title: "打开\(target.title)", operation: { id in
            guard let row = byID[id], store.environments.contains(where: { $0.id == id }) else { throw AppBatchSkip("环境登记已移除") }
            if target == .builtIn { _ = try terminalManager.openPythonSession(row) }
            else { try await PythonSystemTerminal.open(row) }
        }, completion: { selection.subtract($0) })
    }

    private func copyActivations(_ rows: [PythonEnvironment]) {
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var commands: [UUID: String] = [:]
        batch.run(ids: rows.map(\.id), title: "复制激活命令", operation: { id in
            guard let row = byID[id] else { throw AppBatchSkip("环境登记已移除") }
            do { commands[id] = try PythonEnvironmentService.activationCommand(for: row) }
            catch { throw PythonEnvironmentError.invalid("\(row.name) · \(error.localizedDescription)") }
        }, completion: { completed in
            let text = rows.compactMap { commands[$0.id] }.joined(separator: "\n")
            if !text.isEmpty { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
            selection.subtract(completed)
        })
    }

    private func copyActivation(_ environment: PythonEnvironment) {
        do {
            let command = try PythonEnvironmentService.activationCommand(for: environment)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            notice = "已复制激活命令，可粘贴到 zsh 或 bash 终端。"
        } catch { errorMessage = error.localizedDescription }
    }

    private func open(_ environment: PythonEnvironment, target: PythonTerminalTarget, scriptCommand: String? = nil) {
        opening = true
        Task { @MainActor in
            defer { opening = false }
            do {
                if target == .builtIn {
                    _ = try terminalManager.openPythonSession(environment, scriptCommand: scriptCommand)
                    NotificationCenter.default.post(name: .inchspaceSelectTerminal, object: nil)
                } else {
                    try await PythonSystemTerminal.open(environment, scriptCommand: scriptCommand)
                    notice = "已请求系统终端打开环境，激活结果会显示在新终端中。"
                }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func discover() {
        let panel = NSOpenPanel()
        panel.title = "选择要扫描的项目目录"
        panel.message = "只扫描所选目录内有限层级的虚拟环境，不执行发现的 Python 或激活脚本。"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let root = panel.url else { return }
        discovering = true
        Task { @MainActor in
            defer { discovering = false }
            do {
                discovered = try await PythonEnvironmentService.discover(in: root)
                showsDiscovery = true
            } catch { errorMessage = error.localizedDescription }
        }
    }
}

struct PythonEnvironmentActions: View {
    let discovering: Bool
    let onDiscover: () -> Void
    let onAdd: () -> Void
    let onCreate: () -> Void

    @ViewBuilder var body: some View {
        if discovering { ProgressView("正在扫描环境").controlSize(.small) }
        Menu {
            Button("添加已有环境…", systemImage: "folder.badge.plus", action: onAdd)
            Button("扫描文件夹…", systemImage: "magnifyingglass", action: onDiscover).disabled(discovering)
        } label: { Label("导入环境", systemImage: "folder") }
        .menuStyle(.button)
        Button("新建环境", systemImage: "plus", action: onCreate).appPrimaryToolbarAction()
    }
}

struct PythonEnvironmentDetailView: View {
    let environment: PythonEnvironment
    let opening: Bool
    let onOpen: (PythonTerminalTarget) -> Void
    let onCopy: () -> Void
    let onEdit: () -> Void
    let onPackages: () -> Void
    let onScript: () -> Void
    let onReview: () -> Void
    let onRemove: () -> Void
    @State private var inspection: PythonEnvironmentInspection?
    @State private var issue: String?
    @State private var inspecting = true
    @State private var packageCount: Int?

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                detailContent
                    .frame(width: max(0, viewport.size.width - 48), alignment: .leading)
                    .padding(AppTokens.pageMargin)
            }
        }
        .task {
            inspecting = true
            inspection = nil
            issue = nil
            do {
                let value = try await PythonEnvironmentService.inspect(environment)
                guard !Task.isCancelled else { return }
                inspection = value
                inspecting = false
                let count = try? await PythonEnvironmentService.installedPackages(environment).count
                guard !Task.isCancelled else { return }
                packageCount = count
            } catch {
                guard !Task.isCancelled else { return }
                issue = error.localizedDescription
            }
            inspecting = false
        }
    }

    private var detailContent: some View {
        VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
            HStack(alignment: .center, spacing: AppTokens.rowGap) {
                AppIconTile(symbol: "shippingbox", size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(environment.name).font(.title2.weight(.semibold)).textSelection(.enabled)
                    if inspecting {
                        HStack { ProgressView().controlSize(.small); Text("正在检查环境…") }
                            .font(.caption).foregroundStyle(.secondary)
                    } else if let inspection {
                        Text("\(inspection.kind) · Python \(inspection.version)").font(.callout).foregroundStyle(.secondary)
                    } else {
                        Label("环境需要检查", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }
                Spacer(minLength: 4)
                Menu {
                    Button("编辑环境", systemImage: "pencil", action: onEdit)
                    Button("查看环境关联…", systemImage: "point.3.connected.trianglepath.dotted", action: onReview)
                    Button("在访达中显示", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: environment.path)])
                    }
                    Divider()
                    Button("移除登记…", role: .destructive, action: onRemove)
                } label: { Label("环境操作", systemImage: "ellipsis").labelStyle(.iconOnly) }
                .menuStyle(.button)
            }
            if let issue { Text(issue).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack(spacing: AppTokens.rowGap) {
                Menu {
                    Button("在内置终端打开") { onOpen(.builtIn) }
                    Button("在系统终端打开") { onOpen(.system) }
                } label: {
                    Label("打开终端", systemImage: "terminal")
                } primaryAction: {
                    onOpen(environment.terminalTarget)
                }
                .menuStyle(.button)
                .buttonStyle(.bordered)
                Button("运行脚本", systemImage: "play", action: onScript).buttonStyle(.bordered)
            }
            .disabled(opening)
            VStack(alignment: .leading, spacing: 12) {
                pathRow("环境目录", value: environment.path)
                pathRow("Python", value: environment.pythonPath)
                pathRow("工作目录", value: environment.workingDirectory)
                pathRow("默认终端", value: environment.terminalTarget.title)
            }
            .padding(AppTokens.cardPadding)
            .appSurface()
            Button(action: onPackages) {
                HStack(spacing: AppTokens.rowGap) {
                    AppIconTile(symbol: "square.stack.3d.up", size: 32)
                    Text(packageCount.map { "已安装模块 · \($0) 条记录" } ?? "已安装模块").font(.headline).monospacedDigit()
                        .help("查看分发包名称和版本，设置基准后可比较变化")
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .padding(16)
                .appSurface()
            }
            .buttonStyle(AppCardButtonStyle())
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("激活命令").font(.headline)
                    Spacer()
                    Button("复制命令", systemImage: "doc.on.doc", action: onCopy).buttonStyle(.bordered)
                }
                Text((try? PythonEnvironmentService.activationCommand(for: environment)) ?? "环境路径无效，请编辑后重试。")
                    .font(.callout.monospaced())
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text("适用于 zsh 或 bash。激活仅在当前会话生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(AppTokens.cardPadding)
            .appSurface()
            Text("内置终端使用独立 Shell，跳过个人启动脚本。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func pathRow(_ title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: AppTokens.cardPadding) {
            Text(title).foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
