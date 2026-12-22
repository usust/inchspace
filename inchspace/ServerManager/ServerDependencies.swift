import Foundation

/// Build a local snapshot only on demand. No credentials, commands, document
/// contents or remote requests are needed to inspect a connection's dependents.
struct ServerDependencies {
    var sync: FileSyncStore?
    var terminal: TerminalManager?
    var files: RemoteFileWorkspace?

    /// An external text editor may have saved since the last monitoring tick.
    func checkedImpact(of targets: [Server], in servers: [Server]) async -> ServerChangeImpact {
        let ids = Set(targets.map(\.id))
        let routes = ids.union(servers.filter { $0.jumpHostID.map(ids.contains) == true }.map(\.id))
        for tab in files?.tabs ?? [] where tab.editor.documents.contains(where: { routes.contains($0.serverID) }) {
            await tab.editor.checkForChanges()
        }
        return impact(of: targets, in: servers)
    }

    func impact(of targets: [Server], in servers: [Server]) -> ServerChangeImpact {
        let ids = Set(targets.map(\.id))
        let downstream = servers.filter { !ids.contains($0.id) && $0.jumpHostID.map(ids.contains) == true }
        let routes = ids.union(downstream.map(\.id))
        let names = Dictionary(servers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let tasks = sync?.tasks.filter { ids.contains($0.serverID) } ?? []
        var rows: [ServerImpactItem] = []
        for task in tasks {
            let plan = task.planLabel + (task.deletesLocalFiles ? " · 跟随远程删除" : "")
            let protection = task.historyPolicy == nil ? "历史版本未开启" : "历史版本已开启"
            rows.append(.init(id: .sync(task.id), name: task.name, status: plan,
                              detail: "\(names[task.serverID] ?? "服务器") · \(task.remotePath) → Mac · \(task.localPath)\n\(protection)"))
        }
        for server in downstream {
            let gateway = server.jumpHostID.flatMap { names[$0] } ?? "未命名"
            rows.append(.init(id: .server(server.id), name: server.name, status: "经由 \(gateway)", detail: server.endpoint))
        }
        for session in terminal?.sessions ?? [] {
            guard case let .ssh(id, endpoint) = session.kind, routes.contains(id) else { continue }
            rows.append(.init(id: .terminal(session.id), name: session.tabTitle, status: session.connectionState.title,
                              detail: "\(endpoint) · \(session.createdAt.formatted(date: .abbreviated, time: .standard))",
                              canLocate: session.panes.allSatisfy(\.isRunning)))
        }
        let tabs = files?.tabs ?? []
        for tab in tabs {
            guard let server = tab.selectedServer, routes.contains(server.id),
                  tab.connectionState == .connected || tab.connectionState == .connecting else { continue }
            rows.append(.init(id: .tab(tab.id), name: server.name, status: tab.connectionState.title,
                              detail: "\(server.endpoint) · \(tab.remotePath)"))
        }
        for edit in tabs.flatMap(\.editor.documents) where routes.contains(edit.serverID) && (edit.pending || edit.publishing) {
            let status = edit.disconnected ? "已断开" : (edit.task == nil ? "等待回传" : "正在回传")
            rows.append(.init(id: .document(edit.id), name: edit.item.name, status: status,
                              detail: "\(edit.endpoint) · \(edit.item.path)\n本地副本 · \(edit.url.path)",
                              canLocate: edit.pending && edit.task == nil))
        }
        if let files {
            for item in files.transfers.transfers {
                guard item.canCancel || item.isPublishing || item.hasPartialData || item.awaitingConnection else { continue }
                if let route = files.transfers.record(for: item.id)?.route {
                    guard routes.contains(route.target.id) || route.gateway.map({ ids.contains($0.id) }) == true else { continue }
                } else if files.owner(of: item)?.selectedServerID.map(routes.contains) != true { continue }
                let state = item.awaitingConnection ? "待重连" : item.state.title
                let status = [item.serverName, item.direction == .upload ? "上传" : "下载", state].compactMap { $0 }.joined(separator: " · ")
                rows.append(.init(id: .transfer(item.id), name: item.filename, status: status,
                                  detail: "\(item.source) → \(item.destination)"))
            }
        }
        return ServerChangeImpact(items: rows, enabledCount: tasks.count(where: \.enabled),
                                  deletionCount: tasks.count { $0.enabled && $0.deletesLocalFiles },
                                  syncUnavailable: sync?.loadFailed == true)
    }

    /// Called only after dismissing the dashboard sheet. Reuse review-only routes
    /// and existing tabs. Mounting a never-started terminal pane could start SSH.
    func locate(_ target: ServerImpactItem.Location, review: (WorkspaceEntry.Target) -> Void) {
        switch target {
        case .sync(let id): review(.sync(id))
        case .server(let id): review(.server(id))
        case .document(let id): review(.document(id))
        case .transfer(let id): review(.transfer(id))
        case .tab(let id):
            guard let files, let tab = files.tabs.first(where: { $0.id == id }) else { return }
            WorkspaceRoute.request(.remoteFiles) { files.select(tab) }
        case .terminal(let id):
            guard let terminal, terminal.sessions.first(where: { $0.id == id })?.panes.allSatisfy(\.isRunning) == true else { return }
            WorkspaceRoute.request(.terminal) { terminal.select(id) }
        }
    }
}

struct ServerImpactItem: Identifiable, Equatable {
    enum Location: Hashable {
        case sync(UUID), server(UUID), terminal(UUID), tab(UUID), document(UUID), transfer(UUID)

        var group: String {
            switch self {
            case .sync: "同步任务"
            case .server: "经由此跳板机的服务器"
            case .terminal: "SSH 会话"
            case .tab: "远程文件标签页"
            case .document: "等待回传的编辑"
            case .transfer: "未完成传输"
            }
        }
    }
    let id: Location
    let name: String
    let status: String
    let detail: String
    var canLocate = true

    var text: String { "\(id.group) · \(name) · \(status)\n\(detail)" }
}

struct ServerChangeImpact: Equatable {
    let items: [ServerImpactItem]
    let enabledCount: Int
    let deletionCount: Int
    let syncUnavailable: Bool
    var isEmpty: Bool { items.isEmpty && !syncUnavailable }

    func filtered(by query: String) -> [ServerImpactItem] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return items }
        return items.filter { item in
            let text = item.text
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }

    func warning(deleting: Bool) -> String {
        var lines: [String] = []
        if syncUnavailable { lines.append("无法读取同步任务，请先核对任务配置。") }
        if deleting {
            lines.append("服务器资产、连接历史和关联密码将从本机永久移除。关联配置不会自动改绑。")
        } else if enabledCount > 0 {
            lines.append("\(enabledCount) 个自动同步任务仍已启用，后续可能从新地址同步。请先核对目标。")
            if deletionCount > 0 { lines.append("其中 \(deletionCount) 个任务会删除新地址上不存在的本地文件。") }
        }
        if items.contains(where: { item in
            switch item.id {
            case .document, .transfer: true
            default: false
            }
        }) {
            lines.append("建议先处理未完成的传输和编辑。")
        }
        return lines.joined(separator: "\n")
    }
}
