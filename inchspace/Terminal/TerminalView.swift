import Combine
import SwiftUI

struct TerminalView: WorkspacePage {
    @ObservedObject var manager: TerminalManager
    @ObservedObject var serverManager: ServerManager
    @ObservedObject private var copilot: TerminalAICopilotController
    let openSFTP: (Server, String?) -> Void
    @SceneStorage("terminal.tabOrder") private var tabOrder = ""
    @SceneStorage("terminal.inspector") private var restoresInspector = false
    @State private var showsAppearance = false
    @State private var pendingClose: TerminalCloseRequest?
    @State private var renaming: TerminalSession?
    @State private var draftName = ""
    @State private var tabSearch: TerminalTabSearch.Request?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(manager: TerminalManager, serverManager: ServerManager, openSFTP: @escaping (Server, String?) -> Void) {
        self.manager = manager
        self.serverManager = serverManager
        self.copilot = manager.aiCopilot
        self.openSFTP = openSFTP
    }

    var pageContent: some View {
        terminalContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .appInspector(isPresented: Binding(get: { copilot.isSidebarVisible && manager.selectedSession != nil },
                                               set: { copilot.isSidebarVisible = $0 }), storageKey: "terminal.inspectorWidth", width: copilot.settings.sidebarWidth) {
                if let session = manager.selectedSession {
                    AICopilotSidebar(controller: copilot, session: session)
                        .id(session.id)
                }
            }
        .appWindowToolbar(.terminal, subtitle: sessionSummary) { toolbarActions }
        .disabled(tabSearch != nil)
        .preference(key: WorkspaceEditorPresented.self, value: tabSearch != nil)
        .sheet(item: $tabSearch) { request in
            TerminalTabSearchSheet(manager: manager, savedOrder: tabOrder) { target, query in
                guard tabSearch?.id == request.id, target.isAvailable(manager.session(id: target.id), query: query) else { return }
                tabSearch = nil
                manager.select(target.id)
            } cancel: {
                if tabSearch?.id == request.id { tabSearch = nil }
            }
        }
        .onDisappear { tabSearch = nil }
        .onAppear {
            manager.applyPreferences()
            if restoresInspector { copilot.isSidebarVisible = true }
        }
        .onChange(of: copilot.isSidebarVisible) { _, value in restoresInspector = value }
        .onReceive(manager.preferences.objectWillChange) { _ in
            DispatchQueue.main.async { manager.applyPreferences() }
        }
        .alert("重命名终端标签", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { session in
            TextField("标签名称", text: $draftName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                guard manager.session(id: session.id) === session else { return }
                session.renameTab(draftName)
            }.keyboardShortcut(.defaultAction)
        } message: { _ in Text("只更改本次会话的显示名称，留空可恢复终端自动标题。") }
        .alert("关闭“\(pendingClose?.session.tabTitle ?? "终端")”？", isPresented: Binding(
            get: { pendingClose != nil },
            set: { if !$0 { pendingClose = nil } }
        ), presenting: pendingClose) { request in
            Button("取消", role: .cancel) {}
            Button(request.paneID == nil ? "关闭会话" : "关闭分屏", role: .destructive) {
                request.perform(in: manager, order: order)
            }
        } message: { request in
            if case let .ssh(_, endpoint) = request.session.kind { Text(endpoint) }
            Text(request.paneID == nil ? "关闭后，该会话中所有分屏的前台进程都会结束。" : "关闭后，该分屏的前台进程也会结束。")
        }
        .appCommands {
            if tabSearch == nil {
                for command in terminalCommands {
                    // Menu items can outlive the page state that created them.
                    AppCommand(command.title, key: command.key, modifiers: command.modifiers) {
                        if tabSearch == nil { command.action() }
                    }
                }
            }
        }
    }

    @AppCommandBuilder private var terminalCommands: [AppCommand] {
        AppCommand("新建会话", key: "n") { manager.openLocalSession() }
        AppCommand("新建本地终端", key: "t") { manager.openLocalSession() }
        AppCommand("终端外观…") { showsAppearance = true }
        if let session = manager.selectedSession {
            AppCommand("查找已打开的标签页…", action: findTabs)
            AppCommand("重命名终端标签…") { rename(session) }
            AppCommand(session.isTabPinned ? "取消固定终端标签" : "固定终端标签") { session.isTabPinned.toggle() }
            if let server = manager.sftpServer(for: session, in: serverManager.servers) {
                AppCommand("打开 SFTP 文件 · \(server.name)") { openFiles(for: session) }
            }
            AppCommand("查找终端历史", key: "f") { session.showSearch() }
            AppCommand("显示或隐藏 AI 助手", key: "i", modifiers: [.command, .option]) { copilot.isSidebarVisible.toggle() }
            AppCommand("左右分屏", key: "d") { manager.split(.vertical) }
            AppCommand("上下分屏", key: "d", modifiers: [.command, .shift]) { manager.split(.horizontal) }
            AppCommand("关闭当前分屏或会话", key: "w", modifiers: [.command, .shift], action: closeActivePane)
            AppCommand("上一个会话", key: "[", modifiers: [.command, .shift]) { selectRelative(-1) }
            AppCommand("下一个会话", key: "]", modifiers: [.command, .shift]) { selectRelative(1) }
            AppCommand("放大字号", key: "+") { session.increaseFontSize() }
            AppCommand("缩小字号", key: "-") { session.decreaseFontSize() }
            AppCommand("重置字号", key: "0") { session.resetFontSize() }
            AppCommand("清除屏幕", key: "k") { session.clearScrollback() }
            for (index, item) in orderedSessions.prefix(9).enumerated() {
                AppCommand("会话 \(index + 1) · \(item.tabTitle)", key: KeyEquivalent(Character(String(index + 1)))) { manager.select(item.id) }
            }
        }
        for server in serverManager.servers {
            AppCommand("连接 · \(server.name)") { open(server) }
        }
    }

    private var sessionSummary: String {
        guard manager.sessions.count == 1, let session = manager.selectedSession else {
            return manager.sessions.isEmpty ? "" : "\(manager.sessions.count) 个会话"
        }
        let marker = [session.isTabPinned ? "已固定" : nil, session.tabColor == .none ? nil : session.tabColor.rawValue + "标记"]
            .compactMap { $0 }.map { " · " + $0 }.joined()
        guard case .ssh(_, let endpoint) = session.kind else { return session.tabTitle + marker }
        let name = session.tabName ?? manager.sftpServer(for: session, in: serverManager.servers)?.name ?? session.title
        return "\(name) · \(endpoint) · \(session.connectionState.title)" + marker
    }

    private var terminalContent: some View {
        VStack(spacing: 0) {
            if manager.sessions.count > 1 {
                TerminalTabBar(manager: manager, sessions: orderedSessions, move: moveSession, rename: rename, findTabs: findTabs) {
                    requestClose(TerminalCloseRequest($0))
                }
            }
            if let session = manager.selectedSession {
                terminalWorkspace(primary: session)
            } else {
                emptyState
            }
        }
    }

    @ViewBuilder
    private var toolbarActions: some View {
        if let session = manager.selectedSession {
            if session.kind.isRemote {
                let server = manager.sftpServer(for: session, in: serverManager.servers)
                Button("打开 SFTP 文件", systemImage: "folder") {
                    openFiles(for: session)
                }
                .disabled(server == nil)
                .help(server.map { "在远程文件中打开\($0.name)的当前目录" } ?? "请确认服务器和跳板机仍已保存且地址一致。SFTP 仅支持单层跳板机。")
            }
            Button {
                session.showSearch()
            } label: { toolbarSymbol("magnifyingglass") }
            .accessibilityLabel("搜索终端历史")
            .help("搜索终端历史（⌘F）")

            Button {
                copilot.isSidebarVisible.toggle()
            } label: { Label("AI 助手", systemImage: "sparkles") }
            .foregroundStyle(copilot.isSidebarVisible ? Color.accentColor : .primary)
            .accessibilityValue(copilot.isSidebarVisible ? "已打开" : "已关闭")
            .labelStyle(.iconOnly)
            .help("打开或关闭 AI 助手（⌥⌘I）")
        }
        Menu("更多操作", systemImage: "ellipsis") {
            if let session = manager.selectedSession {
                TerminalTabOptions(session: session, rename: { rename(session) })
                Divider()
                Button("左右分屏", systemImage: "rectangle.split.2x1") { manager.split(.vertical) }
                Button("上下分屏", systemImage: "rectangle.split.1x2") { manager.split(.horizontal) }
                if session.panes.count > 1 {
                    Button("关闭当前分屏", systemImage: "xmark.rectangle") { closeActivePane() }
                }
                Divider()
            }
            Button("终端外观…", systemImage: "paintpalette") { showsAppearance = true }
            if let session = manager.selectedSession {
                Button("清除屏幕") { session.clearScrollback() }
                Button("重置字号") { session.resetFontSize() }
            }
        }
        .labelStyle(.iconOnly).help("更多终端操作")
        .popover(isPresented: $showsAppearance) {
            TerminalThemeChooser(preferences: manager.preferences).padding(16).frame(width: 360)
        }
        if manager.sessions.isEmpty {
            newTerminalMenu.labelStyle(.titleAndIcon)
        } else {
            newTerminalMenu.appPrimaryToolbarAction()
        }
    }

    private func toolbarSymbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.body.weight(.medium))
            .symbolRenderingMode(.monochrome)
            .frame(width: 18, height: 18)
    }

    private var newTerminalMenu: some View {
        Menu {
            Button("新建本地终端", systemImage: "laptopcomputer") {
                manager.openLocalSession()
            }
            if !recentServers.isEmpty {
                Divider()
                Section("最近连接") {
                    ForEach(recentServers) { server in
                        Button(server.name, systemImage: "server.rack") { open(server) }
                    }
                }
            }
            if !serverManager.servers.isEmpty {
                Divider()
                Section("选择服务器") {
                    ForEach(serverManager.servers) { server in
                        Button(server.name, systemImage: "server.rack") { open(server) }
                    }
                }
            }
        } label: {
            Label("新建会话", systemImage: "plus")
        } primaryAction: {
            manager.openLocalSession()
        }
        .help("新建终端（⌘T）")
    }

    private func terminalWorkspace(primary session: TerminalSession) -> some View {
        TerminalWorkspaceView(session: session, closeActivePane: closeActivePane)
    }

    private var emptyState: some View {
        let recent = recentServers.prefix(3)
        return VStack(spacing: AppTokens.cardPadding) {
            OverviewToolIcon(.terminal, size: 62)
            Text("打开终端会话").font(AppTokens.pageTitle).accessibilityAddTraits(.isHeader)
            Button("新建本地终端", systemImage: "plus") {
                manager.openLocalSession()
            }
            .buttonStyle(WorkspacePrimaryButtonStyle())
            .help("新建本地终端（⌘T）")

            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                    Text("最近连接").font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach(recent) { server in
                        Button { open(server) } label: {
                            HStack(spacing: AppTokens.rowGap) {
                                OverviewServerIcon(isMac: serverManager.detectedSystems[server.id] == .macOS || server.operatingSystem == .macOS)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(server.name).font(.headline)
                                    Text(server.host).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                                .lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                                Text("连接").foregroundStyle(Color.accentColor).fixedSize()
                            }
                            .padding(.horizontal, AppTokens.rowGap)
                            .frame(minHeight: 56)
                            .appSurface()
                        }
                        .buttonStyle(AppCardButtonStyle())
                        .help("连接到\(server.name)（\(server.host)）")
                    }
                }
                .frame(maxWidth: 356).padding(.top, AppTokens.inlineGap)
            }
        }
        .padding(AppTokens.compactMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var recentServers: [Server] {
        var seen = Set<UUID>()
        return serverManager.history
            .sorted { $0.connectedAt > $1.connectedAt }
            .compactMap { history -> Server? in
                guard seen.insert(history.serverID).inserted else { return nil }
                return serverManager.servers.first { $0.id == history.serverID }
            }
    }

    private func open(_ server: Server) {
        serverManager.connect(to: server)
    }

    private func openFiles(for session: TerminalSession) {
        guard manager.selectedSession === session,
              let server = manager.sftpServer(for: session, in: serverManager.servers) else { return }
        openSFTP(server, session.activePane.sftpDirectory)
    }

    private func requestClose(_ request: TerminalCloseRequest) {
        guard tabSearch == nil else { return }
        if request.needsConfirmation(in: manager) { pendingClose = request }
        else { request.perform(in: manager, order: order) }
    }

    private func closeActivePane() {
        guard let session = manager.selectedSession else { return }
        requestClose(TerminalCloseRequest(session, activePaneOnly: true))
    }

    private func rename(_ session: TerminalSession) {
        guard tabSearch == nil else { return }
        draftName = session.tabTitle
        renaming = session
    }

    private func findTabs() {
        guard tabSearch == nil, pendingClose == nil, renaming == nil, !showsAppearance, !manager.sessions.isEmpty else { return }
        tabSearch = TerminalTabSearch.Request()
    }

    private var order: TerminalTabOrder { TerminalTabOrder(sessions: manager.sessions, saved: tabOrder) }
    private var orderedSessions: [TerminalSession] { order.ids.compactMap(manager.session(id:)) }

    private func moveSession(_ source: UUID, _ target: UUID) {
        if let moved = order.moving(source, to: target) { tabOrder = moved }
    }

    private func selectRelative(_ offset: Int) {
        if let id = order.relative(to: manager.selectedSessionID, offset: offset) { manager.select(id) }
    }

}

private struct TerminalWorkspaceView: View {
    @ObservedObject var session: TerminalSession
    let closeActivePane: () -> Void

    var body: some View {
        if let maximizedID = session.maximizedPaneID, let maximized = session.pane(id: maximizedID) {
            pane(maximized)
        } else {
            paneLayout(session.paneLayout)
                // NSSplitView extends a flush edge under the revealed navigation sidebar.
                .padding(.horizontal, 1)
        }
    }

    private func paneLayout(_ layout: TerminalPaneLayout) -> AnyView {
        switch layout {
        case .pane(let id):
            guard let terminalPane = session.pane(id: id) else { return AnyView(EmptyView()) }
            return AnyView(pane(terminalPane))
        case .split(.vertical, let first, let second):
            return AnyView(HSplitView {
                paneLayout(first)
                paneLayout(second)
            }
            .background(.background))
        case .split(.horizontal, let first, let second):
            return AnyView(VSplitView {
                paneLayout(first)
                paneLayout(second)
            }
            .background(.background))
        }
    }

    private func pane(_ terminalPane: TerminalPane) -> some View {
        let isActive = session.activePaneID == terminalPane.id
        return VStack(spacing: 0) {
            if session.panes.count > 1 {
                HStack(spacing: 8) {
                    Button(session.tabTitle) { session.activate(terminalPane) }
                        .font(.caption).buttonStyle(.plain).lineLimit(1)
                        .accessibilityLabel("激活\(session.tabTitle)的此分屏")
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                    Spacer()
                    Button("关闭分屏", systemImage: "xmark") {
                        session.activate(terminalPane)
                        closeActivePane()
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("关闭此分屏")
                    .accessibilityLabel("关闭\(session.tabTitle)的此分屏")
                }
                .frame(height: 24).padding(.horizontal, 8)
            }
            ZStack(alignment: .topTrailing) {
                TerminalCanvas(pane: terminalPane).id(terminalPane.id)
                if terminalPane.connectionState == .error || terminalPane.connectionState == .disconnected {
                    disconnectedControl(terminalPane).padding(12)
                } else if session.kind.isRemote && terminalPane.connectionState == .connecting {
                    AppStatusBadge(terminalPane.connectionState.title, severity: terminalPane.connectionState.severity)
                        .padding(8).background(.background, in: Capsule()).padding(12)
                }
            }
        }
        .frame(minWidth: 160, minHeight: 120)
        .overlay {
            if isActive && session.panes.count > 1 {
                Rectangle().strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1).allowsHitTesting(false)
            }
        }
        .contextMenu {
            Button("新建垂直分屏", systemImage: "rectangle.split.2x1") {
                session.activate(terminalPane)
                session.split(.vertical)
            }
            Button("新建水平分屏", systemImage: "rectangle.split.1x2") {
                session.activate(terminalPane)
                session.split(.horizontal)
            }
            Divider()
            Button(session.maximizedPaneID == terminalPane.id ? "还原分屏" : "最大化当前分屏", systemImage: "arrow.up.left.and.arrow.down.right") {
                session.toggleMaximize(terminalPane.id)
            }
            Button("关闭当前分屏", systemImage: "xmark.rectangle", role: .destructive) {
                session.activate(terminalPane)
                closeActivePane()
            }
        }
    }

    private func disconnectedControl(_ pane: TerminalPane) -> some View {
        HStack(spacing: 8) {
            AppStatusBadge(pane.connectionState.title, severity: pane.connectionState.severity)
            if let error = pane.lastError {
                Text(error).font(.caption).lineLimit(1).help(error)
            }
            if session.kind.isRemote {
                Button("重新连接") { pane.reconnect() }
                    .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(AppTokens.surfaceCard, in: Capsule())
        .overlay { Capsule().strokeBorder(Color.primary.opacity(0.10)) }
    }
}
