import SwiftUI

struct WorkspaceOverview: WorkspacePage {
    @ObservedObject var runner: RunnerStore
    @ObservedObject var servers: ServerManager
    @ObservedObject var sync: FileSyncStore
    @AppStorage(RecentTools.storageKey) private var recent = RecentTools()
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()
    @AppStorage("overview.showFavorites") private var showFavorites = false
    @Environment(\.openDestination) private var open
    @Environment(\.overviewLibrary) private var library
    @State private var taskEditor: RunnerTaskEditorRequest?
    @State private var logTaskID: UUID?

    var pageContent: some View {
        dashboard
            .navigationTitle(SidebarDestination.overview.title)
            .appCommands {
                AppCommand("新建任务…", key: "n", action: newTask)
            }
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
            let layout = OverviewLayout(size: geometry.size)
            ScrollView {
                VStack(alignment: .leading, spacing: layout.gap) {
                    summary(layout)
                    shortcuts(layout)
                    let cards = layout.stacksCards
                        ? AnyLayout(VStackLayout(spacing: AppTokens.cardPadding))
                        : AnyLayout(HStackLayout(alignment: .top, spacing: AppTokens.cardPadding))
                    cards {
                        OverviewConnections(servers: servers, sync: sync, layout: layout)
                        taskPanel(layout)
                    }
                }
                .frame(maxWidth: AppTokens.browserWidth)
                .padding(.horizontal, AppTokens.compactMargin)
                .padding(.vertical, layout.margin)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func summary(_ layout: OverviewLayout) -> some View {
        VStack(alignment: .leading, spacing: layout.compact ? 10 : 16) {
            Text("这台 Mac").font(.system(size: layout.compact ? 30 : 38, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: layout.compact ? 12 : 20) {
                Button("\(servers.servers.count) 台服务器") { open(.servers) }
                    .accessibilityIdentifier("overview.summary.servers")
                Divider()
                Button("\(runner.tasks.count) 个任务") { open(.runner) }
                    .accessibilityIdentifier("overview.summary.runner")
                Divider()
                Text("\(runner.runningCount + sync.running.count) 项运行中")
                    .help("运行任务 \(runner.runningCount) 项，文件同步 \(sync.running.count) 项")
            }
            .buttonStyle(.plain).font(.system(size: layout.compact ? 14 : 16, weight: .medium))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8).frame(height: 20)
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
                Image(.overviewLake).resizable().scaledToFill()
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .offset(y: -proxy.size.width * 0.016)
                    .accessibilityHidden(true)
            }
        }
        .clipShape(.rect(cornerRadius: AppTokens.radiusPanel))
    }

    private func shortcuts(_ layout: OverviewLayout) -> some View {
        let tools = OverviewShortcuts(recent: recent, pins: pins, showFavorites: showFavorites)
        return VStack(alignment: .leading, spacing: layout.compact ? 6 : 12) {
            HStack {
                Text(tools.title).font(layout.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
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
            Text(server.name).font(layout.itemTitle).lineLimit(1).truncationMode(.middle).help(server.name)
            Spacer(minLength: 0)
            Button("连接") { servers.connect(to: server) }
                .buttonStyle(WorkspaceOutlineButtonStyle()).fixedSize()
                .accessibilityLabel("连接到\(server.name)").help("在终端中连接到\(server.name)")
        }.frame(maxHeight: .infinity)
    }

    private var syncRow: some View {
        HStack(spacing: AppTokens.rowGap) {
            Button { open(.fileSync) } label: {
                HStack(spacing: AppTokens.rowGap) {
                    OverviewSyncIcon()
                    VStack(alignment: .leading, spacing: 3) {
                        Text("文件同步").font(layout.itemTitle)
                        Text(sync.running.isEmpty ? "\(sync.tasks.count) 个任务" : "\(sync.tasks.count) 个任务 · \(sync.running.count) 项同步中")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("管理文件同步").accessibilityIdentifier("overview.sync")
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

struct OverviewLayout {
    let compact: Bool
    let stacksCards: Bool
    let heroHeight: CGFloat
    let panelContentHeight: CGFloat
    var gap: CGFloat { compact ? 14 : AppTokens.sectionGap }
    var margin: CGFloat { compact ? 10 : AppTokens.cardPadding }
    var iconSize: CGFloat { compact ? 48 : 70 }
    var sectionTitle: Font { .system(size: compact ? 15 : 18, weight: .bold) }
    var itemTitle: Font { .system(size: compact ? 13 : 15, weight: .medium) }

    init(size: CGSize) {
        let width = min(AppTokens.browserWidth, max(0, size.width - AppTokens.compactMargin * 2))
        compact = size.height < 710 || width < 740
        stacksCards = width < 630
        // Keep the laptop in the center crop of the 3:1 artwork, including on short windows.
        heroHeight = max(150, width * 0.195, min(width * 0.24, size.height * 0.31))
        panelContentHeight = min(260, max(4 * AppTokens.minRowHeight, size.height - heroHeight - (compact ? 216 : 296)))
    }
}

struct OverviewShortcuts {
    static let common: [SidebarDestination] = [.terminal, .hotspot, .remoteFiles, .portManager, .developer, .archiveCleaner]
    let title: String
    let items: [SidebarDestination]

    init(recent: RecentTools, pins: PinnedTools, showFavorites: Bool) {
        if showFavorites {
            title = "收藏"
            items = Array(pins.destinations.prefix(6))
        } else if recent.destinations.count < 6 {
            title = recent.destinations.isEmpty ? "常用工具" : "快捷工具"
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
