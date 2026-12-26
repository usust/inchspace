import AppKit

/// Materialize menu rows only while the user opens the status item. Never include commands,
/// full paths, credentials, or private arguments. Linked conversation titles stay local and
/// appear only after the user explicitly attaches that conversation to a project.
struct WorkspaceMenuSnapshot {
    let pending: [WorkspaceEntry]
    let running: [WorkspaceEntry]
    let favorites: [WorkspaceEntry]
    let recent: [WorkspaceEntry]

    init(_ sources: WorkspaceSources, defaults: UserDefaults = .standard) {
        let sync = sources.sync, runner = sources.runner, remote = sources.remote
        let trust = Set(sync.tasks.map(\.id).filter(sync.isAwaitingTrust))
        var issues = WorkspaceActivity.failures(tasks: runner.tasks, snapshots: runner.snapshots, sync: sync.tasks,
                                                running: sync.running, trust: trust, watchFailures: sync.watchFailuresForReview)
        issues += WorkspaceActivity.transfers(remote.transfers.transfers)
        for tab in remote.tabs {
            for file in tab.editor.documents where file.pending && file.task == nil {
                issues.append(.init(id: .document(file.id), title: file.item.name, subtitle: "等待回传"))
            }
        }
        for session in sources.chat?.sessions ?? [] {
            if let approval = session.approval {
                issues.append(.init(id: .approval(approval.id), title: "AI 对话", subtitle: "等待确认"))
            }
        }
        pending = WorkspaceActivity.distinct(issues)
        var active: [WorkspaceEntry] = []
        for task in runner.tasks where runner.snapshots[task.id]?.state == .running {
            active.append(.init(id: .task(task.id), title: task.name, subtitle: "命令任务"))
        }
        for task in sync.tasks where sync.running.contains(task.id) {
            active.append(.init(id: .sync(task.id), title: task.name, subtitle: "文件同步"))
        }
        for item in remote.transfers.transfers where item.state == .transferring {
            active.append(.init(id: .transfer(item.id), title: item.filename, subtitle: item.direction == .download ? "下载" : "上传"))
        }
        running = active
        let pins = PinnedTools(rawValue: defaults.string(forKey: PinnedTools.storageKey) ?? "")
        favorites = (pins.destinations.isEmpty ? [.projects, .runner, .fileSync, .terminal, .toolbox] : pins.destinations).map { WorkspaceEntry.tool($0) }
        recent = Array(WorkspaceRecentResources(defaults: defaults).entries(in: sources).prefix(6))
    }
}

extension AppVisibilityController {
    func appendQuickActions(to menu: NSMenu) {
        guard let workspaceSources else { return }
        let data = WorkspaceMenuSnapshot(workspaceSources)
        menu.addItem(.separator())
        addSection("待处理 · \(data.pending.count)", entries: data.pending, to: menu, pending: true)
        addSection("运行中 · \(data.running.count)", entries: data.running, to: menu)
        addSection("常用工具", entries: data.favorites, to: menu)
        if !data.recent.isEmpty { addSection("最近查看", entries: data.recent, to: menu) }
    }

    private final class MenuSelection: NSObject {
        let target: WorkspaceEntry.Target
        let pending: Bool
        init(_ target: WorkspaceEntry.Target, pending: Bool) { self.target = target; self.pending = pending }
    }

    private func addSection(_ heading: String, entries: [WorkspaceEntry], to parent: NSMenu, pending: Bool = false) {
        let section = parent.addItem(withTitle: heading, action: nil, keyEquivalent: "")
        guard !entries.isEmpty else { return }
        let sub = NSMenu(title: heading)
        parent.setSubmenu(sub, for: section)
        for entry in entries {
            let title: String
            if case .tool = entry.id { title = entry.title } else { title = "\(entry.title) · \(entry.subtitle)" }
            let item = sub.addItem(withTitle: String(title.prefix(80)), action: #selector(reviewStatusItem(_:)), keyEquivalent: "")
            item.image = NSImage(systemSymbolName: entry.id.page.systemImage, accessibilityDescription: nil)
            item.target = self
            item.representedObject = MenuSelection(entry.id, pending: pending)
        }
    }

    @objc private func reviewStatusItem(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? MenuSelection else { return }
        review(selection.target, pending: selection.pending)
    }
}
