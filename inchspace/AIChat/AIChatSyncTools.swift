import Foundation

/// The model can request a sync action, but never supplies an endpoint or directory.
@MainActor
struct AIChatSyncTools {
    let store: FileSyncStore
    let servers: ServerManager

    private struct Selection: Encodable {
        var task: FileSyncTask
        let server: Server?
        let transferID: UUID?
        let awaitingTrust: Bool
    }

    func targets(for tool: AIChatTool) throws -> [AIChatToolTarget] {
        try requireLoadedTasks()
        if tool == .syncStatus { return [] }
        return try store.tasks.compactMap { try selection($0, for: tool) }
    }

    private func requireLoadedTasks() throws {
        guard !store.loadFailed, !(store.tasks.isEmpty && store.errorMessage != nil),
              Set(store.tasks.map(\.id)).count == store.tasks.count else { throw AIChatToolError.unavailable }
    }

    private func selection(_ task: FileSyncTask, for tool: AIChatTool) throws -> AIChatToolTarget? {
        let matching = servers.servers.filter { $0.id == task.serverID }
        guard matching.count <= 1 else { throw AIChatToolError.unavailable }
        let server = matching.first
        let running = store.running.contains(task.id)
        let awaitingTrust = store.isAwaitingTrust(task.id)
        switch tool {
        case .syncDetail: break
        case .syncPause: guard task.enabled else { return nil }
        case .syncCancel: guard running, store.transferIDs[task.id] != nil else { return nil }
        case .syncRun, .syncResume:
            guard let server, server.jumpHostID == nil, !task.deletesLocalFiles, task.validationError == nil,
                  !awaitingTrust, !running, tool != .syncResume || !task.enabled else { return nil }
        default: throw AIChatToolError.invalidCall
        }
        // These local fields are shown for target selection only. Never share task names,
        // directory paths, server configuration, watcher output or sync logs.
        let source = server.map { "\($0.name) · \($0.endpoint)" } ?? "未找到服务器"
        var detail = "\(task.mode.title) · \(task.enabled ? "已启用" : "已暂停")\(running ? " · 正在同步" : "")"
        detail += "\n\(source)\n远程 \(task.remotePath) → 本机 \(task.localPath)"
        if tool == .syncResume {
            if let watcher = task.realtime {
                detail += "\n将在服务器启动已有监听程序 \(watcher.executable)"
            } else {
                detail += "\n同步间隔 \(task.interval.formatted()) 秒"
            }
        }
        var selection = Selection(task: task, server: server, transferID: store.transferIDs[task.id], awaitingTrust: awaitingTrust)
        selection.task.log = "" // Exclude the raw transfer log even from the temporary fingerprint.
        return .sync(try .init(id: task.id, title: task.name, detail: detail, configuration: selection), tool: tool)
    }

    private func approvedTask(_ tool: AIChatTool, target: AIChatToolTarget?) throws -> FileSyncTask {
        guard case .sync(let approved, let requested) = target, requested == tool,
              let task = store.tasks.first(where: { $0.id == approved.id }),
              try selection(task, for: tool) == target else { throw AIChatToolError.staleTarget }
        return task
    }

    func execute(_ tool: AIChatTool, target: AIChatToolTarget?) async throws -> AIChatToolOutput {
        try Task.checkCancellation()
        try requireLoadedTasks()
        if tool == .syncStatus {
            guard target == nil else { throw AIChatToolError.staleTarget }
            let tasks = store.tasks
            let enabled = tasks.filter(\.enabled).count
            let realtime = tasks.filter { $0.mode == .realtime }.count
            let failed = tasks.filter { $0.lastFailure != nil && !store.running.contains($0.id) }.count
            let pending = tasks.filter { store.isAwaitingTrust($0.id) }.count
            return .init("文件同步共 \(tasks.count) 个任务，定时 \(tasks.count - realtime) 个，实时 \(realtime) 个。"
                         + "自动同步已启用 \(enabled) 个，已暂停 \(tasks.count - enabled) 个。正在同步 \(store.running.count) 个，最近一次失败 \(failed) 个。"
                         + (pending > 0 ? "待确认主机身份 \(pending) 个。" : ""))
        }
        var task = try approvedTask(tool, target: target)
        switch tool {
        case .syncDetail: return .init(status(of: task))
        case .syncRun, .syncResume:
            guard store.isReady(for: servers), let server = servers.servers.first(where: { $0.id == task.serverID })
            else { throw AIChatToolError.unavailable }
            let destination: FileSyncTransferTarget
            do {
                destination = try await .prepare(server: server, task: task)
            } catch is CancellationError { throw CancellationError() }
            catch { throw AIChatToolError.staleTarget }
            try Task.checkCancellation()
            guard store.isReady(for: servers) else { throw AIChatToolError.unavailable }
            task = try approvedTask(tool, target: target)
            if tool == .syncRun {
                guard store.run(task.id, approved: destination) != nil else { throw AIChatToolError.unavailable }
                return .init("已提交一次从服务器到本机的同步请求，自动计划不变。请在文件同步中核实结果，按需确认主机身份。", submitted: true)
            }
            task.enabled = true
            guard store.save(task, approved: destination) else { throw AIChatToolError.executionFailed }
            return .init("已恢复所选任务的自动同步，后续将按原计划运行。请在文件同步中核实传输结果。")
        case .syncPause:
            let running = store.running.contains(task.id)
            task.enabled = false
            guard store.save(task) else { throw AIChatToolError.executionFailed }
            return .init("已暂停所选任务的自动同步。" + (running ? "已请求取消当前传输，不回滚已写入的文件。" : ""))
        case .syncCancel:
            store.cancel(task.id)
            return .init("已请求取消本次文件同步，不回滚已写入的文件，自动计划不变。", submitted: true)
        default: throw AIChatToolError.invalidCall
        }
    }

    private func status(of task: FileSyncTask) -> String {
        let state: String
        if store.running.contains(task.id) { state = "正在同步" }
        else if store.isAwaitingTrust(task.id) { state = "待在文件同步中确认主机身份" }
        else if task.lastFailure != nil { state = "最近一次同步失败" }
        else if task.log.hasPrefix("同步已取消") { state = "最近一次同步已取消" }
        else if let success = task.lastSuccess, success >= (task.lastAttempt ?? .distantPast) { state = "最近一次同步成功" }
        else if task.lastAttempt == nil { state = "尚未同步" }
        else { state = "最近一次同步结果未知" }
        let deletion = task.deletesLocalFiles ? "已开启跟随删除，须在文件同步中手动启动或恢复。" : "未开启跟随删除。"
        var detail = "所选任务使用\(task.mode.title)，自动同步\(task.enabled ? "已启用" : "已暂停")，\(state)。\(deletion)"
        if task.mode == .realtime, task.enabled {
            let status = store.watchStatus[task.id] ?? ""
            if status.hasPrefix("实时监听中") { detail += "实时监听中。" }
            else if status.hasPrefix("正在连接") { detail += "正在连接监听服务。" }
            else { detail += "实时监听尚未就绪。" }
        }
        return detail
    }
}
