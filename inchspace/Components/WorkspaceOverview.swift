import SwiftUI

struct WorkspaceOverview: WorkspacePage {
    @ObservedObject var runner: RunnerStore
    @ObservedObject var servers: ServerManager
    @ObservedObject var sync: FileSyncStore
    @AppStorage(RecentTools.storageKey) private var recent = RecentTools()
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()
    @AppStorage("overview.showFavorites") private var showFavorites = false
    @Environment(\.openDestination) private var open
    @Environment(\.workspaceActivity) private var activity
    @Environment(\.overviewLibrary) private var library
    @Environment(\.workspaceProjects) private var projects
    @AppStorage(OverviewModules.storageKey) private var modules = OverviewModules()
    @AppStorage(WorkspaceRecentResources.storageKey) private var viewed = WorkspaceRecentResources()
    @State private var taskEditor: RunnerTaskEditorRequest?
    @State private var logTaskID: UUID?

    var pageContent: some View {
        dashboard
            .navigationTitle(SidebarDestination.overview.title)
            .appCommands {
                AppCommand("新建任务…", key: "n", action: newTask)
            }
            .preference(key: WorkspaceEditorPresented.self, value: taskEditor != nil)
            .sheet(item: $taskEditor) { request in
                RunnerTaskEditor(request: request, store: runner).id(request.id)
            }
            .sheet(item: $logTaskID) { id in
                if let task = runner.tasks.first(where: { $0.id == id }) {
                    RunnerLogView(store: runner, task: task)
                }
            }
            .alert(item: $runner.presentedError) { error in
                Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("好")))
            }
    }

    private func newTask() { taskEditor = RunnerTaskEditorRequest(task: nil) }

    private func showTools() { library.wrappedValue = OverviewLibraryState(browsing: true) }

    private var dashboard: some View {
        GeometryReader { geometry in
            let recent = modules.visible.contains(.resources) ? activity.recent() : []
            let pinned = projects?.projects.filter(\.pinned) ?? []
            let visible = modules.visible.filter { module in
                switch module {
                case .activity: !activity.items.isEmpty
                case .resources: !recent.isEmpty
                case .projects: !pinned.isEmpty
                default: true
                }
            }
            let layout = OverviewLayout(size: geometry.size, hasActivity: visible.contains(.activity))
            ScrollView {
                VStack(alignment: .leading, spacing: layout.gap) {
                    ForEach(OverviewModules.rows(visible), id: \.self) { row in
                        let stack = layout.stacksCards || row.count == 1
                            ? AnyLayout(VStackLayout(spacing: AppTokens.cardPadding))
                            : AnyLayout(HStackLayout(alignment: .top, spacing: AppTokens.cardPadding))
                        stack {
                            ForEach(row) { module in
                                switch module {
                                case .summary: summary(layout)
                                case .activity:
                                    if let first = activity.items.first { activitySummary(first) }
                                case .shortcuts: shortcuts(layout)
                                case .connections: OverviewConnections(servers: servers, sync: sync, layout: layout)
                                case .runner: taskPanel(layout)
                                case .projects: projectLinks(pinned)
                                case .resources: resourceLinks(recent)
                                }
                            }
                        }
                    }
                    if visible.isEmpty {
                        ContentUnavailableView {
                            Label("暂无可显示的内容", systemImage: "rectangle.3.group")
                        } actions: { Button("恢复默认总览") { modules = OverviewModules() } }
                    }
                }
                .frame(maxWidth: AppTokens.browserWidth)
                .padding(.horizontal, AppTokens.compactMargin)
                .padding(.vertical, layout.margin)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func projectLinks(_ pinned: [WorkspaceProject]) -> some View {
        let names = WorkspaceProject.displayNames(projects?.projects ?? pinned)
        return AppSection("固定项目") {
            Button("全部项目", systemImage: "chevron.forward") { open(.projects) }.buttonStyle(.link)
        } content: {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 195), spacing: 10)], spacing: 10) {
                ForEach(pinned) { project in
                    let name = names[project.id] ?? project.name
                    Button { activity.review(.project(project.id)) } label: {
                        HStack(spacing: 10) {
                            OverviewToolIcon(.projects, size: 32)
                            Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Image(systemName: "pin.fill").foregroundStyle(.secondary)
                        }.padding(12).appSurface()
                    }.buttonStyle(AppCardButtonStyle()).help("查看项目 · \(name)")
                }
            }
        }
    }

    private func resourceLinks(_ entries: [WorkspaceEntry]) -> some View {
        AppSection("最近查看的资源") {
            Menu("管理最近资源", systemImage: "ellipsis.circle") {
                Button("清除最近资源记录") { viewed = WorkspaceRecentResources() }
            }.labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        } content: {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 10)], spacing: 10) {
                ForEach(entries.prefix(6)) { entry in
                    Button { activity.review(entry.id) } label: {
                        HStack(spacing: 10) {
                            OverviewToolIcon(entry.id.page, size: 32)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                Text(entry.subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }.padding(12).appSurface()
                    }.buttonStyle(AppCardButtonStyle()).help("\(entry.title) · \(entry.subtitle)")
                }
            }
        }
    }

    private func activitySummary(_ first: WorkspaceEntry) -> some View {
        Button {
            if activity.items.count == 1 { activity.reviewIssue(first.id) } else { activity.showAll() }
        } label: {
            HStack(spacing: AppTokens.inlineGap) {
                Image(systemName: "tray.full.fill").foregroundStyle(AppSeverity.warning.color)
                Text("\(activity.items.count) 项待处理").fontWeight(.semibold).monospacedDigit()
                Text(first.title).lineLimit(1).truncationMode(.middle)
                Text(first.subtitle).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                if activity.items.count > 1 { Text("查看全部").foregroundStyle(Color.accentColor) }
                Image(systemName: "chevron.forward").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, AppTokens.rowGap).frame(minHeight: 34)
            .background(AppSeverity.warning.color.opacity(0.09), in: .rect(cornerRadius: AppTokens.radiusCard))
        }
        .buttonStyle(AppCardButtonStyle())
        .accessibilityIdentifier("overview.pending")
    }

    private func summary(_ layout: OverviewLayout) -> some View {
        VStack(alignment: .leading, spacing: layout.compact ? 9 : 12) {
            Text("这台 Mac").font(.system(size: layout.compact ? 28 : 34, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: layout.compact ? 8 : 14) {
                Button("\(servers.servers.count) 台服务器") { open(.servers) }
                    .accessibilityIdentifier("overview.summary.servers")
                Divider()
                Button("\(runner.tasks.count) 个命令任务") { open(.runner) }
                    .accessibilityIdentifier("overview.summary.runner")
                Divider()
                Button("\(sync.tasks.count) 个同步任务") { open(.fileSync) }
                    .accessibilityIdentifier("overview.summary.sync")
                Divider()
                runningSummary
            }
            .buttonStyle(.plain).font(.system(size: layout.compact ? 13 : 15, weight: .medium))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8).frame(height: 20)
            .frame(maxWidth: layout.statWidth, alignment: .leading)
            HStack(spacing: 10) {
                let height: CGFloat = layout.compact ? 34 : 38
                Button(LaunchItemCategory.application.sectionTitle, systemImage: SidebarDestination.workspace.systemImage) { open(.workspace) }
                    .buttonStyle(WorkspacePrimaryButtonStyle(height: height, minWidth: layout.compact ? 116 : 130))
                    .accessibilityIdentifier("overview.summary.workspace")
                    .help("打开启动台的应用收藏（⇧⌘L）")
                Button(action: newTask) {
                    Label("新建任务", systemImage: "plus")
                        .font(.system(size: 15, weight: .medium)).lineLimit(1)
                        .frame(minWidth: layout.compact ? 110 : 120, minHeight: height)
                        .background(.primary.opacity(0.09), in: .rect(cornerRadius: height * 0.27))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("新建命令任务（⌘N）")
            }
        }
        .padding(.leading, layout.compact ? 26 : 38)
        .frame(maxWidth: .infinity, minHeight: layout.heroHeight, alignment: .leading)
        .background {
            GeometryReader { proxy in
                let width = min(proxy.size.width, proxy.size.height / 0.205)
                // Blend the empty side of the artwork into the wide banner without cropping the laptop.
                ZStack(alignment: .trailing) {
                    Image(.overviewLake).resizable()
                    Image(.overviewLake).resizable().scaledToFill()
                        .frame(width: width, height: proxy.size.height)
                        .offset(y: -width * 0.016)
                        .mask(LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: UnitPoint(x: 0.32, y: 0.5)))
                }
                .accessibilityHidden(true)
            }
        }
        .clipShape(.rect(cornerRadius: AppTokens.radiusPanel))
    }

    @ViewBuilder private var runningSummary: some View {
        let running = OverviewRunningTasks(tasks: runner.tasks, snapshots: runner.snapshots,
                                           sync: sync.tasks, running: sync.running)
        if running.count == 0 {
            Text("0 项运行中")
        } else {
            Menu("\(running.count) 项运行中") {
                if !running.commands.isEmpty {
                    Section("命令任务（\(running.commands.count)）") {
                        ForEach(running.commands) { task in
                            Button(task.name) { activity.review(.task(task.id)) }
                        }
                    }
                }
                if !running.syncs.isEmpty {
                    Section("文件同步（\(running.syncs.count)）") {
                        ForEach(running.syncs) { task in
                            Button(task.name) { activity.review(.sync(task.id)) }
                        }
                    }
                }
            }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityIdentifier("overview.summary.running")
            .help("查看正在运行的 \(running.commands.count) 个命令任务和 \(running.syncs.count) 个同步任务")
        }
    }

    private func shortcuts(_ layout: OverviewLayout) -> some View {
        let tools = OverviewShortcuts(recent: recent, pins: pins, showFavorites: showFavorites)
        return VStack(alignment: .leading, spacing: layout.compact ? 6 : 12) {
            HStack {
                Picker("工具区域", selection: $showFavorites) {
                    Text(OverviewShortcuts.recentTitle(recent)).tag(false)
                    Text("收藏").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityIdentifier("overview.shortcuts.mode")
                Spacer()
                Button("项目工作区", systemImage: SidebarDestination.projects.systemImage) { open(.projects) }
                    .font(layout.itemTitle).buttonStyle(.link).padding(.trailing, AppTokens.rowGap)
                Button(action: showTools) {
                    HStack(spacing: 5) {
                        Text("全部工具")
                        Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                    }
                }.font(layout.itemTitle).buttonStyle(.link).help("浏览全部工具（⌘K）")
            }
            .padding(.horizontal, 6)
            if tools.items.isEmpty {
                Button("从全部工具中选择要固定到收藏的工具", action: showTools)
                    .buttonStyle(.link).frame(maxWidth: .infinity, minHeight: layout.iconSize + 28)
            } else {
                let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 6)
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(tools.items) { item in
                        let isPinned = pins.destinations.contains(item)
                        let pinTitle = isPinned ? "取消固定" : "固定到收藏"
                        Button { open(item) } label: {
                            VStack(spacing: layout.compact ? 7 : 10) {
                                OverviewToolIcon(item, size: layout.iconSize)
                                Text(item.title).font(layout.itemTitle).lineLimit(1).minimumScaleFactor(0.85)
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 7)
                        }
                        .buttonStyle(AppCardButtonStyle()).help(item.summary)
                        .accessibilityIdentifier("overview.shortcut.\(item.rawValue)")
                        .contextMenu {
                            Button(pinTitle, systemImage: isPinned ? "pin.slash" : "pin") { pins.toggle(item) }
                        }
                        .accessibilityAction(named: Text(pinTitle)) { pins.toggle(item) }
                    }
                }
            }
        }
    }

    private func taskPanel(_ layout: OverviewLayout) -> some View {
        OverviewPanel(layout: layout) {
            Button { open(.runner) } label: {
                HStack {
                    Text("运行中心").font(layout.sectionTitle)
                    Spacer()
                    if runner.tasks.count > 4 { Text("全部 \(runner.tasks.count) 项").foregroundStyle(.secondary) }
                    Image(systemName: "arrow.up.right").font(.title3).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("打开运行中心")
        } content: {
            if runner.tasks.isEmpty {
                VStack(spacing: 10) {
                    OverviewToolIcon(.runner, size: 44)
                    Text("还没有命令任务").font(.headline)
                    Button("新建任务", action: newTask).buttonStyle(.link)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let tasks = runner.overviewTasks
                ForEach(tasks) { task in
                    if task.id != tasks.first?.id { Divider().padding(.leading, 32 + AppTokens.rowGap) }
                    taskRow(task, layout: layout)
                }
            }
        }
    }

    private func taskRow(_ task: RunnerTask, layout: OverviewLayout) -> some View {
        let state = runner.snapshots[task.id]?.state ?? .stopped
        return HStack(spacing: 10) {
            Button { logTaskID = task.id } label: {
                HStack(spacing: AppTokens.rowGap) {
                    WorkspaceTaskIcon(task: task)
                    Text(task.name).lineLimit(1).truncationMode(.middle).font(layout.itemTitle)
                    Spacer(minLength: 0)
                    if state != .stopped {
                        AppStatusBadge(state.title, severity: state.severity, symbol: state.symbol).fixedSize()
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("查看“\(task.name)”的日志")
            let action = state.isActive ? "查看日志" : "启动任务"
            Button {
                if state.isActive { logTaskID = task.id } else { runner.start(task.id) }
            } label: {
                Image(systemName: state.isActive ? "text.page" : "play.circle")
                    .font(.system(size: 25, weight: .light)).foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("\(action) · \(task.name)").help("\(action) · \(task.name)")
        }
        .frame(maxHeight: .infinity)
        .contextMenu {
            Button("查看日志", systemImage: "text.page") { logTaskID = task.id }
            Button("编辑任务…", systemImage: "pencil") { taskEditor = RunnerTaskEditorRequest(task: task) }
        }
    }
}

private struct OverviewConnections: View {
    @ObservedObject var servers: ServerManager
    @ObservedObject var sync: FileSyncStore
    let layout: OverviewLayout
    @State private var addingServer = false
    @Environment(\.openDestination) private var open
    @Environment(\.workspaceActivity) private var activity

    var body: some View {
        OverviewPanel(layout: layout) {
            HStack {
                Button { open(.servers) } label: {
                    HStack {
                        Text("服务器").font(layout.sectionTitle)
                        if servers.servers.count > 2 { Text("全部 \(servers.servers.count) 台 ›").foregroundStyle(.secondary) }
                    }
                }.buttonStyle(.plain).help("管理所有服务器")
                Spacer()
                Button("添加服务器", systemImage: "plus") { addingServer = true }
                    .labelStyle(.iconOnly).font(.title3).buttonStyle(.plain).help("添加服务器")
            }
        } content: {
            let items = servers.overviewServers
            if items.isEmpty {
                VStack(spacing: 8) {
                    OverviewServerIcon(isMac: false)
                    Button("添加第一台服务器") { addingServer = true }.buttonStyle(.link)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ForEach(items) { server in
                    serverRow(server)
                    if server.id != items.last?.id { Divider().padding(.leading, 54 + AppTokens.rowGap) }
                }
            }
            Divider()
            syncRow
        }
        .sheet(isPresented: $addingServer) { ServerEditorView(manager: servers, server: nil) { _ in } }
        .alert(item: $servers.presentedError) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("好")))
        }
    }

    private func serverRow(_ server: Server) -> some View {
        let mac = servers.detectedSystems[server.id] == .macOS || server.operatingSystem == .macOS
        return HStack(spacing: AppTokens.rowGap) {
            OverviewServerIcon(isMac: mac)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name).font(layout.itemTitle).lineLimit(1).truncationMode(.middle).help(server.name)
                let status = servers.statuses[server.id] ?? ServerStatus()
                Button {
                    Task { await servers.refreshStatus(for: server) }
                } label: {
                    ServerStatusLabel(status: status)
                }
                .buttonStyle(.plain)
                .disabled(status.availability == .checking)
                .accessibilityHint("重新检测\(server.name)的 SSH 连接")
                .help("检测\(server.name)的 SSH 连接")
            }
            Spacer(minLength: 0)
            Button("连接") { servers.connect(to: server) }
                .buttonStyle(WorkspaceOutlineButtonStyle()).fixedSize()
                .accessibilityLabel("连接到\(server.name)").help("在终端中连接到\(server.name)")
        }.frame(maxHeight: .infinity)
    }

    private var syncRow: some View {
        let failures = activity.items.filter { $0.id.page == .fileSync }
        return HStack(spacing: AppTokens.rowGap) {
            Button {
                if failures.count > 1 { activity.showAll() }
                else if let first = failures.first { activity.reviewIssue(first.id) }
                else { open(.fileSync) }
            } label: {
                HStack(spacing: AppTokens.rowGap) {
                    OverviewSyncIcon()
                    VStack(alignment: .leading, spacing: 3) {
                        Text("文件同步").font(layout.itemTitle)
                        if let first = failures.first {
                            Label("\(failures.count) 项待处理 · \(first.title)", systemImage: "exclamationmark.circle.fill")
                                .font(.callout).foregroundStyle(AppSeverity.error.color).lineLimit(1)
                        } else {
                            Text(sync.running.isEmpty ? "\(sync.tasks.count) 个任务" : "\(sync.tasks.count) 个任务 · \(sync.running.count) 项同步中")
                                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(failures.isEmpty ? "管理文件同步" : "查看待处理同步事项").accessibilityIdentifier("overview.sync")
            Button {
                NotificationCenter.default.post(name: .inchspaceCreateFileSync, object: nil)
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(WorkspaceOutlineButtonStyle()).accessibilityLabel("新建同步任务")
            .disabled(servers.servers.isEmpty)
            .help(servers.servers.isEmpty ? "请先添加服务器" : "新建同步任务")
        }
        .frame(height: layout.panelContentHeight / 3)
    }
}

private struct OverviewPanel<Header: View, Content: View>: View {
    let layout: OverviewLayout
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 6) {
            header().frame(height: 26)
            VStack(spacing: 0, content: content)
                .frame(maxWidth: .infinity)
                .frame(height: layout.panelContentHeight)
        }
        .padding(.horizontal, layout.compact ? 16 : 20).padding(.vertical, layout.compact ? 10 : 16)
        .appSurface(cornerRadius: AppTokens.radiusPanel)
    }
}

struct OverviewRunningTasks {
    let commands: [RunnerTask]
    let syncs: [FileSyncTask]
    var count: Int { commands.count + syncs.count }

    init(tasks: [RunnerTask], snapshots: [UUID: RunnerTaskSnapshot], sync: [FileSyncTask], running: Set<UUID>) {
        // The runner also treats starting and paused processes as active for lifecycle management.
        commands = tasks.filter { snapshots[$0.id]?.state == .running }
        syncs = sync.filter { running.contains($0.id) }
    }
}

struct OverviewLayout {
    let compact: Bool
    let stacksCards: Bool
    let heroHeight: CGFloat
    let statWidth: CGFloat
    let panelContentHeight: CGFloat
    var gap: CGFloat { compact ? 10 : 18 }
    var margin: CGFloat { compact ? 10 : AppTokens.cardPadding }
    var iconSize: CGFloat { compact ? 48 : 70 }
    var sectionTitle: Font { .system(size: compact ? 15 : 18, weight: .bold) }
    var itemTitle: Font { .system(size: compact ? 13 : 15, weight: .medium) }

    init(size: CGSize, hasActivity: Bool = false) {
        let width = min(AppTokens.browserWidth, max(0, size.width - AppTokens.compactMargin * 2))
        compact = size.height < 710 || width < 740
        stacksCards = width < 630
        let activityHeight: CGFloat = hasActivity ? (compact ? 44 : 52) : 0
        let minimumRows = 4 * AppTokens.minRowHeight
        // Reserve the controls, margins and card headers before fitting the illustration.
        let available = size.height - (compact ? 208 : 278) - activityHeight
        let ideal = max(150, width * 0.195)
        heroHeight = max(compact ? 138 : 162, min(ideal, available - minimumRows))
        statWidth = max(0, width * 0.62 - (compact ? 26 : 38))
        panelContentHeight = min(260, max(minimumRows, available - heroHeight))
    }
}

struct OverviewShortcuts {
    static let common: [SidebarDestination] = [.terminal, .hotspot, .remoteFiles, .portManager, .developer, .archiveCleaner]
    let title: String
    let items: [SidebarDestination]

    static func recentTitle(_ recent: RecentTools) -> String {
        if recent.destinations.isEmpty { return "常用工具" }
        return recent.destinations.count < 6 ? "快捷工具" : "最近使用"
    }

    init(recent: RecentTools, pins: PinnedTools, showFavorites: Bool) {
        if showFavorites {
            title = "收藏"
            items = Array(pins.destinations.prefix(6))
        } else if recent.destinations.count < 6 {
            title = Self.recentTitle(recent)
            let suggestions = Self.common.filter { !recent.destinations.contains($0) }
            items = Array((recent.destinations + suggestions).prefix(6))
        } else {
            title = "最近使用"
            items = recent.destinations
        }
    }
}

extension ServerManager {
    var overviewServers: [Server] {
        Array(servers.sorted { isFavorite($0) && !isFavorite($1) }.prefix(2))
    }
}

extension RunnerStore {
    var overviewTasks: [RunnerTask] {
        func priority(_ task: RunnerTask) -> Int {
            if snapshots[task.id]?.state.isActive == true { return 2 }
            return task.isFavorite ? 1 : 0
        }
        return Array(tasks.sorted { priority($0) > priority($1) }.prefix(4))
    }
}

enum OverviewModule: String, CaseIterable, Identifiable {
    case summary, activity, projects, shortcuts, connections, runner, resources
    var id: Self { self }
    nonisolated var title: String {
        switch self {
        case .summary: "这台 Mac"
        case .activity: "待处理事项"
        case .projects: "固定项目"
        case .shortcuts: "工具和收藏"
        case .connections: "服务器与文件同步"
        case .runner: "运行中心"
        case .resources: "最近查看的资源"
        }
    }
}

nonisolated struct OverviewModules: RawRepresentable, Equatable {
    static let storageKey = "overview.modules"
    var order = OverviewModule.allCases
    var hidden: Set<OverviewModule> = []
    var visible: [OverviewModule] { order.filter { !hidden.contains($0) } }
    init() {}
    init(rawValue: String) {
        var seen = Set<OverviewModule>()
        var parsed: [OverviewModule] = []
        for token in rawValue.split(separator: ",") {
            let disabled = token.first == "-"
            guard let module = OverviewModule(rawValue: String(disabled ? token.dropFirst() : token)),
                  seen.insert(module).inserted else { continue }
            parsed.append(module)
            if disabled { hidden.insert(module) }
        }
        order = parsed + order.filter { !seen.contains($0) }
        if visible.isEmpty { hidden = [] }
    }
    var rawValue: String { order.map { (hidden.contains($0) ? "-" : "") + $0.rawValue }.joined(separator: ",") }
    static func rows(_ modules: [OverviewModule]) -> [[OverviewModule]] {
        var rows: [[OverviewModule]] = []
        for module in modules {
            if (module == .connections && rows.last == [.runner]) || (module == .runner && rows.last == [.connections]) {
                rows[rows.count - 1].append(module)
            } else { rows.append([module]) }
        }
        return rows
    }
}

struct OverviewModuleEditor: View {
    @AppStorage(OverviewModules.storageKey) private var modules = OverviewModules()
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            AppFeatureTitle("自定义总览", subtitle: "勾选要显示的模块，拖动或使用箭头调整顺序。没有内容的动态模块会自动隐藏。")
            List {
                ForEach(modules.order) { module in
                    HStack {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
                        Toggle(module.title, isOn: Binding(get: { !modules.hidden.contains(module) }, set: { value in
                            if value { modules.hidden.remove(module) } else { modules.hidden.insert(module) }
                        })).toggleStyle(.checkbox).disabled(modules.visible == [module])
                        Spacer()
                        shift(module, by: -1)
                        shift(module, by: 1)
                    }.frame(height: 32)
                }.onMove { offsets, index in modules.order.move(fromOffsets: offsets, toOffset: index) }
            }.listStyle(.inset).frame(height: 298)
            HStack {
                Button("恢复默认") { modules = OverviewModules() }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }.padding(AppTokens.pageMargin).frame(width: 446)
    }

    private func shift(_ module: OverviewModule, by step: Int) -> some View {
        let index = modules.order.firstIndex(of: module) ?? 0
        let title = step < 0 ? "上移" : "下移"
        return Button("\(title)\(module.title)", systemImage: step < 0 ? "chevron.up" : "chevron.down") {
            modules.order.swapAt(index, index + step)
        }.labelStyle(.iconOnly).buttonStyle(.borderless).disabled(!modules.order.indices.contains(index + step)).help(title)
    }
}
