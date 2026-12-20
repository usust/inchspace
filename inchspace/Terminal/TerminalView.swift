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
    @State private var pendingClose: TerminalSession?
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
        .appWindowToolbar(.terminal, subtitle: manager.sessions.isEmpty ? "" : "\(manager.sessions.count) 个会话") { toolbarActions }
        .onAppear {
            manager.applyPreferences()
            if restoresInspector { copilot.isSidebarVisible = true }
        }
        .onChange(of: copilot.isSidebarVisible) { _, value in restoresInspector = value }
        .onReceive(manager.preferences.objectWillChange) { _ in
            DispatchQueue.main.async { manager.applyPreferences() }
        }
        .alert("关闭“\(pendingClose?.title ?? "终端")”？", isPresented: Binding(
            get: { pendingClose != nil },
            set: { if !$0 { pendingClose = nil } }
        )) {
            Button("取消", role: .cancel) { pendingClose = nil }
            Button("关闭终端", role: .destructive) {
                if let pendingClose { manager.close(pendingClose) }
                pendingClose = nil
            }
        } message: {
            Text("关闭后，该终端中的前台进程也会结束。")
        }
        .appCommands {
            AppCommand("新建会话", key: "n") { manager.openLocalSession() }
            AppCommand("新建本地终端", key: "t") { manager.openLocalSession() }
            AppCommand("终端外观…") { showsAppearance = true }
            if let session = manager.selectedSession {
                if let server = manager.sftpServer(for: session, in: serverManager.servers) {
                    AppCommand("打开 SFTP 文件 · \(server.name)") { openSFTP(server, session.workingDirectory) }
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
                    AppCommand("会话 \(index + 1) · \(item.title)", key: KeyEquivalent(Character(String(index + 1)))) { manager.select(item.id) }
                }
            }
            for server in serverManager.servers {
                AppCommand("连接 · \(server.name)") { open(server) }
            }
        }
    }

    private var terminalContent: some View {
        VStack(spacing: 0) {
            if manager.sessions.count > 1 {
                TerminalTabBar(manager: manager, sessions: orderedSessions, move: moveSession, requestClose: requestClose)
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
                    if let server { openSFTP(server, session.workingDirectory) }
                }
                .disabled(server == nil)
                .help(server.map { "打开\($0.name)的 SFTP 文件" } ?? "请确认服务器和跳板机仍已保存且地址一致。SFTP 仅支持单层跳板机。")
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
        newTerminalMenu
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
        .appPrimaryToolbarAction()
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

    private func requestClose(_ session: TerminalSession) {
        if manager.preferences.confirmBeforeClosing && session.isRunning {
            pendingClose = session
        } else {
            manager.close(session)
        }
    }

    private func closeActivePane() {
        guard let session = manager.selectedSession else { return }
        if session.panes.count > 1 {
            _ = session.closePane(session.activePaneID)
        } else {
            requestClose(session)
        }
    }

    private var orderedSessions: [TerminalSession] {
        let ids = tabOrder.split(separator: ",").compactMap { UUID(uuidString: String($0)) }
        return ids.compactMap(manager.session(id:)) + manager.sessions.filter { !ids.contains($0.id) }
    }

    private func moveSession(_ source: UUID, _ target: UUID) {
        var ids = orderedSessions.map(\.id)
        guard let old = ids.firstIndex(of: source), let new = ids.firstIndex(of: target), old != new else { return }
        ids.remove(at: old)
        ids.insert(source, at: new)
        tabOrder = ids.map(\.uuidString).joined(separator: ",")
    }

    private func selectRelative(_ offset: Int) {
        let tabs = orderedSessions
        guard let index = tabs.firstIndex(where: { $0.id == manager.selectedSessionID }) else { return }
        manager.select(tabs[(index + offset + tabs.count) % tabs.count].id)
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
                    Button(session.title) { session.activate(terminalPane) }
                        .font(.caption).buttonStyle(.plain).lineLimit(1)
                        .accessibilityLabel("激活\(session.title)的此分屏")
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                    Spacer()
                    Button("关闭分屏", systemImage: "xmark") {
                        session.activate(terminalPane)
                        closeActivePane()
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("关闭此分屏")
                    .accessibilityLabel("关闭\(session.title)的此分屏")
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
