import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct XenHistorySheet: ViewModifier {
    @ObservedObject var center: XenAlertCenter

    func body(content: Content) -> some View {
        content.sheet(item: $center.requestedHistoryEvent) { eventID in
            XenAlertsView(center: center, focusedEventID: eventID)
        }
    }
}

struct ServerDashboardView: WorkspacePage {
    @ObservedObject var manager: ServerManager
    @ObservedObject var xenStore: XenStore
    var dependencies = ServerDependencies()
    let openSFTP: (Server) -> Void
    @State private var openClusterID: UUID?
    @State private var showsXenEditor = false
    @SceneStorage("servers.scope") private var scope = "all"
    @SceneSelection<String>("servers.selected") private var selection
    @StateObject private var batch = AppBatchOperation<String>()
    @SceneStorage("servers.search") private var serverSearch = ""
    @SceneStorage("servers.inspector") private var showsInspector = false
    @FocusState private var listFocused: Bool
    @State private var searchRequest = 0
    @State private var editorPresentation: ServerEditorPresentation?
    @State private var showsQuickConnect = false
    @State private var showsSSHImporter = false
    @State private var groupPrompt: DashboardGroupPrompt?
    @Environment(\.workspaceActivity) private var activity
    @State private var impactReview: ServerImpactReview?
    @State private var pendingLocation: ServerImpactItem.Location?
    @State private var pendingGroupDeletion: ServerGroup?

    var pageContent: some View {
        VStack(spacing: 0) {
            if let cluster = xenStore.clusters.first(where: { $0.id == openClusterID }) {
                XenClusterView(store: xenStore, cluster: cluster, addServers: { drafts in
                    editorPresentation = ServerEditorPresentation(virtualMachines: drafts)
                }) { openClusterID = nil }
            } else {
                serverList
                    .appInspector(isPresented: $showsInspector, storageKey: "servers.inspectorWidth", selectionKey: selection, width: 340) {
                        inspectorContent
                    }
                    .appWindowToolbar(.servers, subtitle: serverSummary) { toolbarActions }
                    .focusedSceneValue(\.pageCommands, serverCommands)
            }
        }
        .modifier(XenHistorySheet(center: xenStore.alerts))
        .onChange(of: manager.requestedServerReview, initial: true) { _, id in
            guard let id else { return }
            manager.requestedServerReview = nil
            openClusterID = nil
            scope = "all"
            serverSearch = ""
            selection = [id.uuidString]
            showsInspector = true
        }
        .onChange(of: selection) { _, ids in if ids.isEmpty { showsInspector = false } }
        .sheet(isPresented: $showsXenEditor) {
            XenClusterEditor(store: xenStore) { cluster in
                selection = [cluster.id.uuidString]
                openClusterID = cluster.id
                Task { await xenStore.connect(cluster) }
            }
        }
        .alert("Xen 集群", isPresented: Binding(get: { openClusterID == nil && xenStore.error != nil }, set: { if !$0 { xenStore.error = nil } })) {
            Button("好", role: .cancel) { xenStore.error = nil }
        } message: { Text(xenStore.error ?? "") }
        .sheet(item: $editorPresentation) { presentation in
            ServerEditorView(manager: manager, presentation: presentation, dependencies: dependencies) { ids in
                openClusterID = nil
                scope = "all"
                serverSearch = ""
                selection = Set(ids.map(\.uuidString))
                showsInspector = true
            }
        }
        .sheet(isPresented: $showsQuickConnect) { DashboardQuickConnectView(manager: manager) }
        .sheet(item: $groupPrompt) { prompt in
            DashboardGroupEditor(prompt: prompt) { name in
                if let group = prompt.group {
                    manager.renameGroup(group, to: name)
                } else if let group = manager.createGroup(named: name) {
                    scope = group.id.uuidString
                }
            }
        }
        .fileImporter(
            isPresented: $showsSSHImporter,
            allowedContentTypes: [.plainText, .data],
            allowsMultipleSelection: false
        ) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            manager.importSSHConfiguration(from: url)
        }
        .sheet(item: $impactReview, onDismiss: locateDependency) { review in
            ServerImpactSheet(review: review, servers: manager.servers, dependencies: dependencies, locate: { location in
                pendingLocation = location
                impactReview = nil
            }) {
                guard case .delete = review.action else { return }
                impactReview = nil
                run(.delete, on: review.targets, title: "删除服务器")
            }
        }
        .confirmationDialog(
            pendingGroupDeletion.map { "删除分组“\($0.name)”？" } ?? "删除分组？",
            isPresented: Binding(
                get: { pendingGroupDeletion != nil },
                set: { if !$0 { pendingGroupDeletion = nil } }
            )
        ) {
            Button("删除分组", role: .destructive) {
                if let group = pendingGroupDeletion {
                    manager.deleteGroup(group)
                    if scope == group.id.uuidString { scope = "all" }
                }
                pendingGroupDeletion = nil
            }
        } message: {
            Text("分组中的服务器会保留，并移动到“未分组”。")
        }
        .alert(item: $manager.presentedError) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("好")))
        }
        .task {
            xenStore.retryConfiguration()
            await manager.bootstrap()
        }
    }

    private var serverSummary: String {
        let clusters = xenStore.configurationError == nil ? "\(xenStore.clusters.count) 个 Xen 集群" : "Xen 配置未载入"
        return "\(manager.servers.count) 台服务器 · \(clusters)"
    }

    private var serverList: some View {
        VStack(spacing: 0) {
            if let message = xenStore.configurationError {
                AppBanner(message, severity: .warning, retry: xenStore.retryConfiguration)
                    .padding(.top, AppTokens.rowGap)
            }
            HStack(spacing: AppTokens.rowGap) {
                LocalToolSearchField(prompt: "搜索服务器或集群", text: $serverSearch, focusRequest: searchRequest)
                Picker("分组", selection: $scope) {
                    Text("全部连接").tag("all")
                    Text("收藏").tag("favorites")
                    ForEach(manager.groups.sorted { $0.order < $1.order }) { group in Text(group.name).tag(group.id.uuidString) }
                }.labelsHidden().lineLimit(1).truncationMode(.middle)
                    .frame(minWidth: 100, idealWidth: 124, maxWidth: 180)
                    .help(manager.groups.first { $0.id.uuidString == scope }?.name ?? (scope == "favorites" ? "收藏" : "全部连接"))
                Menu("管理分组", systemImage: "folder.badge.plus") {
                    Button("新建分组…") { groupPrompt = DashboardGroupPrompt() }
                    ForEach(manager.groups) { group in
                        Menu(group.name) {
                            Button("重命名…") { groupPrompt = DashboardGroupPrompt(group: group) }
                            Button("删除分组…", role: .destructive) { pendingGroupDeletion = group }
                        }
                    }
                }.labelStyle(.iconOnly).fixedSize().help("管理分组")
                Spacer(minLength: 0)
            }.padding(.vertical, AppTokens.rowGap)
            List(selection: $selection) {
                if !matchingServers.isEmpty {
                    Section {
                        ForEach(matchingServers) { server in serverRow(server).tag(server.id.uuidString) }
                    } header: {
                        Text("SSH 服务器").font(AppTokens.sectionTitle)
                    }
                }
                if !matchingClusters.isEmpty {
                    Section {
                        ForEach(matchingClusters) { cluster in
                            HStack(spacing: AppTokens.rowGap) {
                                AppIconTile(symbol: "square.stack.3d.up", size: 32).frame(width: 54)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(cluster.name).font(.system(size: 15, weight: .medium)).lineLimit(1).help(cluster.name)
                                    Text(cluster.address).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(cluster.address)
                                }
                                Spacer()
                                let state = xenStore.state(cluster.id)
                                if state.connecting { AppStatusBadge("正在连接", severity: .inProgress) }
                                else if state.connected { AppStatusBadge("已连接", severity: .success) }
                                else if state.connectionError != nil { AppStatusBadge("连接失败", severity: .error) }
                                else { AppStatusBadge("未连接", severity: .neutral, symbol: "wifi.slash") }
                            }.frame(minHeight: 52).tag(cluster.id.uuidString)
                        }
                    } header: {
                        Text("Xen 集群").font(AppTokens.sectionTitle)
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .focused($listFocused)
            .overlay {
                if matchingServers.isEmpty && matchingClusters.isEmpty {
                    if manager.servers.isEmpty && xenStore.configurationError != nil {
                        AppEmptyState("Xen 集群列表暂不可用", symbol: "server.rack",
                                      description: "重新载入配置后，已保存的集群会显示在这里。")
                    } else if manager.servers.isEmpty && xenStore.clusters.isEmpty {
                        AppEmptyState("还没有服务器", symbol: "server.rack", description: "添加服务器或导入 SSH 配置，随后可检查状态、连接终端和同步文件。", actionTitle: "添加服务器") { editorPresentation = ServerEditorPresentation() }
                    } else {
                        AppEmptyState("没有匹配的连接", symbol: "magnifyingglass", description: "调整搜索条件或选择其他分组。", actionTitle: "显示全部") { serverSearch = ""; scope = "all" }
                    }
                }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                let targets = matchingServers.filter { ids.contains($0.id.uuidString) }
                if ids.count == 1, let server = targets.first { actions(for: server) }
                else if !targets.isEmpty { batchActions(targets) }
                if ids.isEmpty { Button("添加服务器…") { editorPresentation = ServerEditorPresentation() } }
                Divider()
                Button("全选可见连接") { selection = Set(visibleIDs) }
                Button("清除选择") { selection.removeAll() }.disabled(selection.isEmpty)
            } primaryAction: { ids in open(ids) }
            .onKeyPress(.return) {
                guard selection.count == 1 else { return .ignored }
                open(selection); return .handled
            }
            .appSelection($selection, visible: visibleIDs)
            .onDeleteCommand { if !batch.running { review(selectedServers, action: .delete) } }
            .appSurface(cornerRadius: AppTokens.radiusPanel)
            if !selection.isEmpty {
                AppBatchBar(count: selection.count, clear: { selection.removeAll() }) {
                    if !selectedServers.isEmpty {
                        if selectedServers.count < selection.count {
                            Text("仅操作 \(selectedServers.count) 台 SSH 服务器").foregroundStyle(.secondary).font(.callout)
                        }
                        Button("检测状态") { run(.check, on: selectedServers, title: "检测状态") }.disabled(batch.running)
                        groupMenu(selectedServers).disabled(batch.running)
                        Menu("更多") { batchActions(selectedServers) }.disabled(batch.running)
                    } else { Button("打开集群") { open(selection) }.disabled(selection.count != 1) }
                }
            }
            AppBatchFeedback(operation: batch)
        }
        .padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.cardPadding)
        .frame(maxWidth: AppTokens.browserWidth).frame(maxWidth: .infinity)
    }

    private func serverRow(_ server: Server) -> some View {
        let system = manager.detectedSystems[server.id]
        return HStack(spacing: AppTokens.rowGap) {
            OverviewServerIcon(isMac: system == .macOS || server.operatingSystem == .macOS)
                .overlay(alignment: .bottomTrailing) {
                    if let system, let asset = system.assetName {
                        Image(asset).resizable().scaledToFit().frame(width: 16, height: 16)
                            .padding(2).background(AppTokens.surfaceCard, in: Circle())
                            .accessibilityLabel(system.title).help(system.title)
                    }
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(server.name).font(.system(size: 15, weight: .medium)).lineLimit(1).truncationMode(.middle).help(server.name)
                Text(server.endpoint).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(server.endpoint)
            }
            Spacer(minLength: 0)
            if manager.isFavorite(server) { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("已收藏") }
            ServerStatusLabel(status: manager.statuses[server.id] ?? ServerStatus()).fixedSize()
            Button("连接") { manager.connect(to: server) }
                .buttonStyle(WorkspaceOutlineButtonStyle()).fixedSize()
                .accessibilityLabel("连接到\(server.name)").help("在终端中连接到\(server.name)")
            ServerFilesButton(server: server, openSFTP: openSFTP)
                .labelStyle(.iconOnly).buttonStyle(.borderless).fixedSize()
                .accessibilityLabel("打开\(server.name)的 SFTP 文件")
            Menu("服务器操作", systemImage: "ellipsis") { actions(for: server) }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize().help("\(server.name)的操作")
        }.frame(minHeight: 52)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 54 + AppTokens.rowGap }
    }

    @ViewBuilder private var inspectorContent: some View {
        if let server = selectedServer {
            ServerDetailPanel(server: server, credential: manager.credential(for: server), group: manager.group(for: server), tags: manager.tags(for: server),
                              status: manager.statuses[server.id] ?? ServerStatus(), lastConnectedAt: manager.lastConnection(for: server),
                              connect: { manager.connect(to: server) }, openSFTP: openSFTP, refresh: { Task { await manager.refreshStatus(for: server) } },
                              edit: { edit(server) }, copyConfiguration: { manager.copyConfiguration(for: server) },
                              inspect: { review([server], action: .inspect) }, delete: { review([server], action: .delete) })
        } else if selection.count > 1 {
            Form { Section("已选 \(selection.count) 个连接") { LabeledContent("SSH 服务器", value: "\(selectedServers.count)"); LabeledContent("Xen 集群", value: "\(selection.count - selectedServers.count)") } }.formStyle(.grouped)
        } else if let cluster = selectedCluster {
            Form {
                Section(cluster.name) {
                    LabeledContent("地址", value: cluster.address)
                    LabeledContent("连接状态", value: xenStore.state(cluster.id).connected ? "已连接" : "未连接")
                    Button("打开集群资源", systemImage: "square.stack.3d.up") { openClusterID = cluster.id }
                }
            }.formStyle(.grouped)
        } else {
            AppEmptyState("请选择服务器", symbol: "server.rack", description: "选择一个连接以查看状态和详细信息。")
        }
    }

    @ViewBuilder private func actions(for server: Server) -> some View {
        Button("查看详情", systemImage: "info.circle") { selection = [server.id.uuidString]; showsInspector = true }
        Button("查看关联项…", systemImage: "point.3.connected.trianglepath.dotted") { review([server], action: .inspect) }
        Button("打开终端", systemImage: "terminal") { manager.connect(to: server) }
        ServerFilesButton(server: server, openSFTP: openSFTP)
        Button("创建同步任务", systemImage: "arrow.triangle.2.circlepath") {
            NotificationCenter.default.post(name: .inchspaceCreateFileSync, object: server.id)
        }
        .disabled(server.jumpHostID != nil)
        .help(server.jumpHostID == nil ? "从这台服务器同步到 Mac" : "文件同步暂不支持跳板机。请选择直连服务器。")
        Button(manager.isFavorite(server) ? "取消收藏" : "收藏", systemImage: "star") { manager.toggleFavorite(server) }
        Menu("移动到分组") {
            Button("未分组") { manager.move(server, to: nil) }
            ForEach(manager.groups) { group in Button(group.name) { manager.move(server, to: group.id) } }
        }
        Divider()
        Button("编辑…", systemImage: "pencil") { edit(server) }
        AppCopyButton("复制 SSH 命令") { manager.sshCommand(for: server) }
        Button("在访达中显示配置文件") { NSWorkspace.shared.activateFileViewerSelecting([manager.configurationFileURL]) }
        Button("复制 SSH 配置") { manager.copyConfiguration(for: server) }
        Button("复制服务器") { run(.duplicate, on: [server], title: "复制服务器") }.disabled(batch.running)
        Button("删除服务器…", role: .destructive) { review([server], action: .delete) }
    }

    @AppCommandBuilder private var serverCommands: [AppCommand] {
        AppCommand("添加服务器…", key: "n") { editorPresentation = ServerEditorPresentation() }
        if xenStore.configurationError == nil {
            AppCommand("添加 Xen 集群…") { showsXenEditor = true }
        }
        AppCommand("导入 SSH 配置…") { showsSSHImporter = true }
        AppCommand("快速连接…") { showsQuickConnect = true }
        AppCommand("定时检测服务器") { manager.periodicChecksEnabled.toggle() }
        AppCommand("检测服务器状态", key: "r") { Task { await manager.refreshAllStatus() } }
        if let server = selectedServer {
            AppCommand("打开 SFTP 文件 · \(server.name)") { openSFTP(server) }
        }
        if !selectedServers.isEmpty && !batch.running {
            AppCommand("复制所选 \(selectedServers.count) 台服务器", key: "d") { run(.duplicate, on: selectedServers, title: "复制服务器") }
            AppCommand("检测所选 \(selectedServers.count) 台服务器") { run(.check, on: selectedServers, title: "检测状态") }
            AppCommand("收藏所选服务器") { run(.favorite(true), on: selectedServers, title: "收藏服务器") }
            AppCommand("取消收藏所选服务器") { run(.favorite(false), on: selectedServers, title: "取消收藏") }
            AppCommand("移到未分组") { run(.move(nil), on: selectedServers, title: "移动分组") }
            for group in manager.groups { AppCommand("移到“\(group.name)”") { run(.move(group.id), on: selectedServers, title: "移动分组") } }
            AppCommand("查看所选服务器的关联项…") { review(selectedServers, action: .inspect) }
            AppCommand("删除所选 \(selectedServers.count) 台服务器…") { review(selectedServers, action: .delete) }
        }
        AppCommand("查找服务器", key: "f") { searchRequest += 1 }
        AppCommand("显示或隐藏服务器检查器", key: "i", modifiers: [.command, .option]) { showsInspector.toggle() }
    }

    @ViewBuilder
    private var toolbarActions: some View {
        Button("检查器", systemImage: "sidebar.right") { showsInspector.toggle() }.help("显示或隐藏服务器检查器")
        Button("快速连接", systemImage: "bolt.fill") { showsQuickConnect = true }
            .labelStyle(.iconOnly).help("快速连接")

        Menu {
            Toggle("定时检测（每 5 分钟）", isOn: $manager.periodicChecksEnabled)
            Button("立即检测全部", systemImage: "arrow.clockwise") {
                Task { await manager.refreshAllStatus() }
            }
        } label: {
            Image(systemName: "ellipsis.circle").frame(width: 18, height: 18)
        }
        .menuStyle(.button)
        .help("连接状态检测")
        .accessibilityLabel("连接状态检测")
        Menu {
            Button("添加服务器…", systemImage: "server.rack") { editorPresentation = ServerEditorPresentation() }
            Button("添加 Xen 集群…", systemImage: "square.stack.3d.up") { showsXenEditor = true }
                .disabled(xenStore.configurationError != nil)
            Divider()
            Button("导入 SSH 配置…", systemImage: "square.and.arrow.down") { showsSSHImporter = true }
        } label: {
            Label("添加", systemImage: "plus")
        }
        .appPrimaryToolbarAction()
        .help("添加服务器、Xen 集群或导入 SSH 配置")
    }

    private var visibleIDs: [String] { matchingServers.map { $0.id.uuidString } + matchingClusters.map { $0.id.uuidString } }
    private var selectedServers: [Server] {
        let ids = selection
        return matchingServers.filter { ids.contains($0.id.uuidString) }
    }
    private var selectedServer: Server? { selection.count == 1 ? selectedServers.first : nil }
    private var selectedCluster: XenCluster? { selection.count == 1 ? xenStore.clusters.first { selection.contains($0.id.uuidString) } : nil }

    private func open(_ ids: Set<String>) {
        guard ids.count == 1, let id = ids.first else { return }
        if let server = manager.servers.first(where: { $0.id.uuidString == id }) { manager.connect(to: server) }
        else if let cluster = xenStore.clusters.first(where: { $0.id.uuidString == id }) { openClusterID = cluster.id }
    }

    private func run(_ action: ServerManager.AssetAction, on targets: [Server], title: String) {
        if case .delete = action {
            let presentation = $impactReview
            ServerImpactReview.delete(targets, manager: manager, batch: batch, review: { presentation.wrappedValue = $0 }) {
                selection.subtract($0); listFocused = true
            }
            return
        }
        let byID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id.uuidString, $0) })
        batch.run(ids: targets.map { $0.id.uuidString }, title: title, operation: { id in
            guard let server = byID[id] else { return }
            try await manager.apply(action, to: server)
        }, completion: { selection.subtract($0); listFocused = true })
    }

    private func groupMenu(_ targets: [Server]) -> some View {
        Menu("移动到分组") {
            Button("未分组") { run(.move(nil), on: targets, title: "移动分组") }
            ForEach(manager.groups) { group in Button(group.name) { run(.move(group.id), on: targets, title: "移动到“\(group.name)”") } }
        }
    }

    @ViewBuilder private func batchActions(_ targets: [Server]) -> some View {
        Group {
            Button("查看关联项…") { review(targets, action: .inspect) }
            Button("检测 \(targets.count) 台服务器") { run(.check, on: targets, title: "检测状态") }
            Button("收藏 \(targets.count) 台服务器") { run(.favorite(true), on: targets, title: "收藏服务器") }
            Button("取消收藏") { run(.favorite(false), on: targets, title: "取消收藏") }
            groupMenu(targets)
            Button("复制所选 \(targets.count) 台服务器") { run(.duplicate, on: targets, title: "复制服务器") }
            AppCopyButton("复制 SSH 命令") { targets.map { manager.sshCommand(for: $0) }.joined(separator: "\n") }
            Button("删除 \(targets.count) 台服务器…", role: .destructive) { review(targets, action: .delete) }
        }.disabled(batch.running)
    }
    private var query: String { serverSearch.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var matchingClusters: [XenCluster] {
        guard scope == "all" else { return [] }
        return xenStore.clusters.filter { query.isEmpty || $0.name.localizedStandardContains(query) || $0.address.localizedStandardContains(query) }
    }
    private var matchingServers: [Server] {
        manager.servers.filter { server in
            (query.isEmpty || server.name.localizedStandardContains(query) || server.endpoint.localizedStandardContains(query)) &&
            (scope == "all" || (scope == "favorites" && manager.isFavorite(server)) || scope == server.groupID?.uuidString)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func edit(_ server: Server) {
        editorPresentation = ServerEditorPresentation(server: server)
    }

    private func review(_ targets: [Server], action: ServerImpactReview.Action) {
        guard !targets.isEmpty else { return }
        impactReview = ServerImpactReview(targets: targets, action: action)
    }

    private func locateDependency() {
        guard let location = pendingLocation else { return }
        pendingLocation = nil
        dependencies.locate(location, review: activity.review)
    }
}

struct DashboardQuickConnectView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var manager: ServerManager
    @State private var host = ""
    @State private var user = NSUserName()
    @State private var port = 22
    @State private var errorMessage: String?

    init(manager: ServerManager, host: String = "") {
        self.manager = manager
        _host = State(initialValue: host)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            AppFeatureTitle("快速连接", tool: .servers)

            VStack(spacing: 12) {
                quickField("IP 地址或域名") { TextField("192.168.1.100", text: $host) }
                HStack(spacing: 12) {
                    quickField("用户名") { TextField("root", text: $user) }
                    quickField("端口") { TextField("22", value: $port, format: .number.grouping(.never)).frame(width: 90) }
                }
            }
            .onChange(of: host) { previous, text in
                if text.count > previous.count + 1, text.contains("@") || text.hasPrefix("ssh ") || text.hasPrefix("ssh://"), let address = QuickSSHAddress(text) { fill(address) }
            }
            .padding(16)
            .appSurface()

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }

            HStack {
                Button("粘贴 SSH 地址", systemImage: "doc.on.clipboard") {
                    guard let text = NSPasteboard.general.string(forType: .string), let address = QuickSSHAddress(text) else {
                        errorMessage = "请粘贴 SSH 命令、user@host 或 ssh:// 地址。"; return
                    }
                    fill(address)
                }
                Spacer()
                Button("取消") { dismiss() }
                Button("连接", action: connect)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(AppTokens.compactMargin)
        .frame(width: AppTokens.sheetCompact)
    }

    private func quickField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.body.weight(.medium))
            content().textFieldStyle(.roundedBorder)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fill(_ address: QuickSSHAddress) {
        host = address.host; user = address.user ?? NSUserName(); port = address.port; errorMessage = nil
    }

    private func connect() {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanUser.isEmpty, (1...65535).contains(port) else {
            errorMessage = "请输入有效的地址、用户名和端口。"
            return
        }
        let server = Server(name: cleanHost, host: cleanHost, user: cleanUser, port: port, credentialID: UUID())
        manager.connect(to: server)
        dismiss()
    }
}

private struct DashboardGroupPrompt: Identifiable {
    let id = UUID()
    var group: ServerGroup?
}

private struct DashboardGroupEditor: View {
    @Environment(\.dismiss) private var dismiss
    let prompt: DashboardGroupPrompt
    let onSave: (String) -> Void
    @State private var name: String

    init(prompt: DashboardGroupPrompt, onSave: @escaping (String) -> Void) {
        self.prompt = prompt
        self.onSave = onSave
        _name = State(initialValue: prompt.group?.name ?? "新分组")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AppFeatureTitle(prompt.group == nil ? "新建分组" : "重命名分组", tool: .servers)
            TextField("分组名称", text: $name).textFieldStyle(.roundedBorder).onSubmit(save)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存", action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(AppTokens.compactMargin)
        .frame(width: AppTokens.sheetCompact)
    }

    private func save() {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        onSave(value)
        dismiss()
    }
}
