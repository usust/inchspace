import CryptoKit
import Foundation

@MainActor
protocol AIChatToolExecuting: AnyObject {
    func targets(for tool: AIChatTool) async throws -> [AIChatToolTarget]
    func unavailableReason(for tool: AIChatTool) -> String?
    func execute(_ action: AIChatToolAction, target: AIChatToolTarget?) async throws -> AIChatToolOutput
}

extension AIChatToolExecuting {
    func unavailableReason(for tool: AIChatTool) -> String? { nil }
}

/// Narrow enough to exercise task routing without launching a process in tests.
@MainActor
protocol AIChatTaskManaging: AnyObject {
    var tasks: [RunnerTask] { get }
    var snapshots: [UUID: RunnerTaskSnapshot] { get }
    var localServices: [RunnerService] { get }
    var presentedError: RunnerPresentedError? { get }
    func isStopping(_ id: UUID) -> Bool
    func startApproved(_ id: UUID) throws
    func stop(_ id: UUID)
    func restartApproved(_ id: UUID) throws
    func togglePause(_ id: UUID)
}

extension RunnerStore: AIChatTaskManaging {}

/// Ephemeral local UI state. Only `AIChatToolOutput.summary` may be shared with the model.
enum AIChatToolTarget: Equatable {
    case task(Snapshot, tool: AIChatTool, state: RunnerTaskState, pid: Int32?, startedAt: Date?)
    case server(Snapshot, tool: AIChatTool)
    case environment(PythonEnvironment, tool: AIChatTool)
    case zip(AIChatZIP)
    case sync(Snapshot, tool: AIChatTool)
    case archive(Snapshot, tool: AIChatTool)
    case transfer(Snapshot)
    case favorite(Snapshot)
    case app(AIChatAppSelection)

    /// Recheck the complete saved configuration without retaining raw commands, environment
    /// variables, bookmarks, or server notes in the approval card.
    struct Snapshot: Equatable {
        let id: UUID
        let title: String
        let detail: String
        let disclosure: String?
        private let fingerprint: SHA256.Digest

        init(id: UUID, title: String, detail: String, configuration: some Encodable, disclosure: String? = nil) throws {
            self.id = id
            self.title = title
            self.detail = detail
            self.disclosure = disclosure
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            guard let data = try? encoder.encode(configuration) else { throw AIChatToolError.unavailable }
            fingerprint = SHA256.hash(data: data)
        }
    }

    var title: String {
        switch self {
        case .task(let item, _, _, _, _), .server(let item, _), .sync(let item, _), .archive(let item, _),
             .transfer(let item), .favorite(let item): item.title
        case .environment(let env, _): env.name
        case .zip(let selection): selection.url.lastPathComponent
        case .app(let app): app.url.lastPathComponent
        }
    }

    var detail: String {
        switch self {
        case .task(let item, _, _, _, _), .server(let item, _), .sync(let item, _), .archive(let item, _),
             .transfer(let item), .favorite(let item): item.detail
        case .environment(let env, _): "环境目录 \(env.path)\n工作目录 \(env.workingDirectory)"
        case .zip(let selection): selection.url.path
        case .app(let app): app.url.path
        }
    }

    func matches(_ tool: AIChatTool) -> Bool {
        switch self {
        case .task(_, let requested, _, _, _): tool == requested && tool.resource == .task
        case .server(_, let requested): tool == requested && tool.resource == .server
        case .environment(_, let requested): tool == requested && tool.resource == .environment
        case .sync(_, let requested): tool == requested && tool.resource == .sync
        case .archive(_, let requested): tool == requested && tool.resource == .archive
        case .transfer: tool.resource == .transfer
        case .favorite: tool.resource == .favorite
        case .app: tool.resource == .app
        case .zip: tool.resource == .zip
        }
    }
}

@MainActor
final class AIChatToolExecutor: AIChatToolExecuting {
    private let runner: any AIChatTaskManaging
    private let servers: ServerManager
    private let terminal: TerminalManager
    private let python: PythonEnvironmentStore
    private let sync: AIChatSyncTools?
    private let archive: AIChatArchiveTools?
    private let developer: AIChatDeveloperTools?
    private let remote: AIChatRemoteTools?
    private let system: AIChatSystemTools?
    private let workspace: AIChatWorkspaceTools?
    private let showSyncEditor: @MainActor (UUID) -> Bool
    private let loadPorts: @Sendable () throws -> [OccupiedPort]
    private let showTerminal: @MainActor () -> Void

    init(runner: any AIChatTaskManaging, servers: ServerManager, terminal: TerminalManager,
         python: PythonEnvironmentStore, sync: AIChatSyncTools? = nil, archive: AIChatArchiveTools? = nil,
         developer: AIChatDeveloperTools? = nil, remote: AIChatRemoteTools? = nil,
         system: AIChatSystemTools? = nil, workspace: AIChatWorkspaceTools? = nil,
         showSyncEditor: @escaping @MainActor (UUID) -> Bool = { _ in false },
         loadPorts: @escaping @Sendable () throws -> [OccupiedPort] = { try PortService.load() },
         showTerminal: @escaping @MainActor () -> Void = {
             NotificationCenter.default.post(name: .inchspaceSelectTerminal, object: nil)
         }) {
        self.runner = runner
        self.servers = servers
        self.terminal = terminal
        self.python = python
        self.sync = sync
        self.archive = archive
        self.developer = developer
        self.remote = remote
        self.system = system
        self.workspace = workspace
        self.showSyncEditor = showSyncEditor
        self.loadPorts = loadPorts
        self.showTerminal = showTerminal
    }

    func targets(for tool: AIChatTool) async throws -> [AIChatToolTarget] {
        try Task.checkCancellation()
        switch tool.resource {
        case .task:
            try requireLoadedTasks()
            return try runner.tasks.compactMap { try taskTarget($0, for: tool) }
        case .server:
            try requireLoadedServers()
            return try servers.servers.compactMap { try serverTarget($0, for: tool) }
        case .environment:
            guard python.errorMessage == nil else { throw AIChatToolError.unavailable }
            return python.environments.map { .environment($0, tool: tool) }
        case .sync:
            guard let sync else { throw AIChatToolError.unavailable }
            return try sync.targets(for: tool)
        case .archive:
            guard let archive else { throw AIChatToolError.unavailable }
            return try archive.targets(for: tool)
        case .transfer:
            guard let remote else { throw AIChatToolError.unavailable }
            return try remote.targets(for: tool)
        case .favorite:
            guard let workspace else { throw AIChatToolError.unavailable }
            return try await workspace.favorites()
        case .none, .zip, .app:
            return []
        }
    }

    func unavailableReason(for tool: AIChatTool) -> String? {
        switch tool {
        case .syncRun, .syncResume:
            "文件同步仅支持直连服务器。请检查任务状态和目录授权，跟随删除和主机身份确认需在文件同步中处理。"
        case .syncCancel: "当前没有正在同步的任务。"
        case .syncPause: "当前没有已启用的同步计划。"
        case .syncDraft: "请先保存一台无需跳板机的服务器。"
        case .archivePreview, .archiveOrganize, .archivePause, .archiveCancel: archive?.unavailableReason(for: tool)
        case .cancelTransfer: "当前没有可以取消的上传或下载。"
        case .openFavorite: "没有可打开的本机收藏或普通网页。请在启动台核实目标。"
        default: nil
        }
    }

    private func requireLoadedTasks() throws {
        if runner.tasks.isEmpty, runner.presentedError != nil { throw AIChatToolError.unavailable }
        guard Set(runner.tasks.map(\.id)).count == runner.tasks.count else { throw AIChatToolError.unavailable }
    }

    private func requireLoadedServers() throws {
        if servers.servers.isEmpty, servers.presentedError != nil { throw AIChatToolError.unavailable }
        guard Set(servers.servers.map(\.id)).count == servers.servers.count else { throw AIChatToolError.unavailable }
    }

    private func taskTarget(_ task: RunnerTask, for tool: AIChatTool) throws -> AIChatToolTarget? {
        guard let current = runner.snapshots[task.id], current.id == task.id else { return nil }
        let stopping = runner.isStopping(task.id)
        guard !stopping || tool == .taskDetail || tool == .stopTask else { return nil }
        switch tool {
        case .taskDetail: break
        case .pauseTask: guard current.state == .running, current.pid != nil else { return nil }
        case .resumeTask: guard current.state == .paused, current.pid != nil else { return nil }
        case .startTask:
            guard !current.state.isActive, current.pid == nil else { return nil }
        case .stopTask, .restartTask:
            guard current.state == .running || current.state == .paused, current.pid != nil else { return nil }
        default: return nil
        }
        var detail = stopping ? "正在停止或等待重启" : current.state.title
        if stopping && tool == .stopTask { detail += "，停止将取消待执行的重启" }
        if tool.isOperation {
            detail += " · \(task.workingDirectoryPath)\n\(TerminalAISecretRedactor.redact(task.command))"
        }
        let selection = try AIChatToolTarget.Snapshot(id: task.id, title: task.name, detail: detail, configuration: task)
        return .task(selection, tool: tool, state: current.state, pid: current.pid, startedAt: current.startedAt)
    }

    private func serverTarget(_ server: Server, for tool: AIChatTool) throws -> AIChatToolTarget? {
        var route = [server]
        var detail = server.endpoint
        if let jumpID = server.jumpHostID, tool.isOperation {
            guard tool != .syncDraft else { return nil }
            guard jumpID != server.id, let jump = servers.servers.first(where: { $0.id == jumpID }) else { return nil }
            route.append(jump)
            detail += "\n跳板机 \(jump.name) · \(jump.endpoint)"
        }
        return .server(try .init(id: server.id, title: server.name, detail: detail, configuration: route), tool: tool)
    }

    func execute(_ action: AIChatToolAction, target: AIChatToolTarget?) async throws -> AIChatToolOutput {
        try Task.checkCancellation()
        guard target?.matches(action.tool) ?? (action.tool.resource == .none) else { throw AIChatToolError.staleTarget }
        guard action.tool == .port || action.port == nil, action.bitwardenQuery == nil else { throw AIChatToolError.invalidCall }
        switch action.tool {
        case .findSettings, .readSettings, .updateSettings, .undoSettings, .openBitwarden:
            // These require conversation-local state and run through AIChatStore.
            throw AIChatToolError.invalidCall
        case .syncStatus, .syncDetail, .syncRun, .syncPause, .syncResume, .syncCancel:
            guard let sync else { throw AIChatToolError.unavailable }
            return try await sync.execute(action.tool, target: target)
        case .archiveStatus, .archivePreview, .archiveOrganize, .archiveCancel, .archivePause:
            guard let archive else { throw AIChatToolError.unavailable }
            return try await archive.execute(action.tool, target: target)
        case .hostsSummary, .environmentSummary, .pathSummary, .sleepSettings, .portSummary:
            guard let developer else { throw AIChatToolError.unavailable }
            return try await developer.execute(action.tool)
        case .hotspotStatus, .translationStatus, .translateImage, .xenSummary:
            guard let system else { throw AIChatToolError.unavailable }
            return try await system.execute(action.tool)
        case .remoteSummary, .cancelTransfer:
            guard let remote else { throw AIChatToolError.unavailable }
            return try await remote.execute(action.tool, target: target)
        case .launchpadSummary, .openFavorite, .codexSummary, .inspectionSummary:
            guard let workspace else { throw AIChatToolError.unavailable }
            return try await workspace.execute(action.tool, target: target)
        case .appLanguages:
            guard case .app(let app) = target else { throw AIChatToolError.staleTarget }
            return try await app.languages(service: AppLanguageService())
        case .serviceSummary:
            if runner.localServices.isEmpty { return .init("运行中心没有本机服务缓存。请在原页面刷新后再查。") }
            return Self.summary("本机服务（缓存状态）", runner.localServices.map(\.state.title))
        case .tasks:
            try requireLoadedTasks()
            let statuses = runner.tasks.map { runner.snapshots[$0.id]?.state.title ?? "状态未知" }
            return Self.summary("运行中心任务", statuses)
        case .servers:
            try requireLoadedServers()
            let statuses = servers.servers.map { (servers.statuses[$0.id]?.availability ?? .unknown).title }
            return Self.summary("服务器（缓存状态）", statuses)
        case .environments:
            guard python.errorMessage == nil else { throw AIChatToolError.unavailable }
            return .init("已保存 \(python.environments.count) 个 Python 环境。")
        case .terminals:
            return Self.summary("终端会话", terminal.sessions.map { $0.kind.isRemote ? "远程" : "本地" })
        case .port:
            guard let port = action.port, (1...65535).contains(port) else { throw AIChatToolError.invalidCall }
            return try await Self.performIO { [loadPorts] in
                let entries = try loadPorts().filter { Int($0.port) == port }
                let types = ["TCP", "UDP"].filter { type in entries.contains { $0.transport == type } }
                guard !types.isEmpty else { return .init("本机端口 \(port) 未发现占用。") }
                return .init("本机端口 \(port) 已占用（\(types.joined(separator: "、"))）。")
            }
        case .zipPreview, .zipClean:
            guard case .zip(let zip) = target else { throw AIChatToolError.staleTarget }
            return try await Self.performIO {
                if action.tool == .zipPreview {
                    let counts = try zip.preview()
                    return .init("ZIP 共 \(counts.total) 项，可清理的 macOS 元数据有 \(counts.matched) 项。")
                }
                guard let copy = try zip.cleanCopy() else { return .init("没有可清理的元数据，未生成副本。") }
                return .init("已另存 ZIP 副本，移除 \(copy.removedPaths.count) 项元数据，保留原件。", file: copy.output)
            }
        case .openTerminal:
            terminal.openLocalSession()
            showTerminal()
            return .init("已新建本地终端会话，未输入命令。")
        case .openPython, .pythonValidate:
            guard case .environment(let env, _) = target, python.errorMessage == nil,
                  python.environments.contains(env) else { throw AIChatToolError.staleTarget }
            if action.tool == .pythonValidate {
                let result = try await Self.performIO {
                    do { try PythonEnvironmentService.validate(env) }
                    catch { return .init("所选 Python 环境结构或工作目录检查未通过，请在 Python 环境中检查。") }
                    return .init("所选 Python 环境结构和工作目录通过检查，未运行解释器。")
                }
                guard python.environments.contains(env) else { throw AIChatToolError.staleTarget }
                return result
            }
            do { try terminal.openPythonSession(env) } catch { throw AIChatToolError.executionFailed }
            showTerminal()
            return .init("已请求在内置终端激活所选 Python 环境。", submitted: true)
        case .connect, .serverDetail, .syncDraft:
            try requireLoadedServers()
            guard case .server(let approved, _) = target, let server = servers.servers.first(where: { $0.id == approved.id }),
                  try serverTarget(server, for: action.tool) == target else { throw AIChatToolError.staleTarget }
            if action.tool == .serverDetail {
                return Self.serverDetail(servers.statuses[server.id] ?? ServerStatus())
            }
            if action.tool == .syncDraft {
                guard showSyncEditor(server.id) else { throw AIChatToolError.unavailable }
                return .init("已请求打开文件同步的新建表单，请手动选择目录并保存。尚未创建任务或传输文件。", submitted: true)
            }
            guard servers.terminalConnectionHandler != nil else { throw AIChatToolError.unavailable }
            try Task.checkCancellation()
            servers.connect(to: server)
            return .init("已请求通过内置终端连接所选服务器，尚未确认连接结果。", submitted: true)
        case .startTask, .stopTask, .restartTask, .pauseTask, .resumeTask, .taskDetail:
            try requireLoadedTasks()
            guard case .task(let approved, _, _, _, _) = target,
                  let task = runner.tasks.first(where: { $0.id == approved.id }),
                  try taskTarget(task, for: action.tool) == target else { throw AIChatToolError.staleTarget }
            try Task.checkCancellation()
            switch action.tool {
            case .taskDetail:
                guard let snapshot = runner.snapshots[task.id] else { throw AIChatToolError.staleTarget }
                if runner.isStopping(task.id) { return .init("所选任务正在停止或等待重启，请稍后重新查询。") }
                return Self.taskDetail(snapshot)
            case .pauseTask, .resumeTask:
                let expected: RunnerTaskState = action.tool == .pauseTask ? .paused : .running
                runner.togglePause(task.id)
                guard runner.snapshots[task.id]?.state == expected else { throw AIChatToolError.executionFailed }
                return .init("所选任务当前状态为\(expected.title)。")
            case .startTask:
                do { try runner.startApproved(task.id) } catch { throw AIChatToolError.staleTarget }
                guard runner.snapshots[task.id]?.state.isActive == true else { throw AIChatToolError.executionFailed }
            case .stopTask: runner.stop(task.id)
            case .restartTask:
                do { try runner.restartApproved(task.id) } catch { throw AIChatToolError.staleTarget }
            default: throw AIChatToolError.invalidCall
            }
            return .init("已向运行中心提交\(action.tool.title)请求，请在运行中心核实最终状态。", submitted: true)
        }
    }

    static func serverDetail(_ status: ServerStatus) -> AIChatToolOutput {
        let metrics = [("CPU", status.cpuPercent), ("内存", status.memoryPercent), ("磁盘", status.diskPercent)]
            .compactMap { label, value -> String? in
                guard let value, (0...100).contains(value) else { return nil }
                return "\(label) \(value.formatted(.number.precision(.fractionLength(0...1))))%"
            }
        let usage = metrics.isEmpty ? "暂无资源数据" : metrics.joined(separator: "，")
        return .init("所选服务器缓存状态为\(status.availability.title)，\(usage)。未重新检测。")
    }

    private static func taskDetail(_ snapshot: RunnerTaskSnapshot) -> AIChatToolOutput {
        var fields = ["所选任务\(snapshot.state.title)"]
        if snapshot.state == .running || snapshot.state == .paused {
            if snapshot.cpuPercent.isFinite, snapshot.cpuPercent >= 0 {
                fields.append("CPU \(snapshot.cpuPercent.formatted(.number.precision(.fractionLength(0...1))))%")
            }
            fields.append("内存 \(snapshot.memoryBytes / 1_048_576) MiB")
            if snapshot.startedAt != nil, let seconds = Int(exactly: snapshot.uptime.rounded(.down)), seconds >= 0 {
                fields.append("启动至今 \(seconds) 秒")
            }
        } else if let code = snapshot.lastExitCode { fields.append("上次退出码 \(code)") }
        return .init(fields.joined(separator: "，") + "。")
    }

    private static func summary(_ name: String, _ statuses: [String]) -> AIChatToolOutput {
        let counts = statuses.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let detail = counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "，")
        return .init("\(name)共 \(statuses.count) 个" + (detail.isEmpty ? "。" : "，\(detail)。"))
    }

    /// Stay in the caller's task so cancellation reaches the ZIP worker and its subprocesses.
    @concurrent private static func performIO(_ operation: @Sendable () throws -> AIChatToolOutput) async throws -> AIChatToolOutput {
        do {
            try Task.checkCancellation()
            let result = try operation()
            try Task.checkCancellation()
            return result
        } catch is CancellationError { throw CancellationError() }
        catch AIChatZIP.Failure.changed { throw AIChatToolError.staleTarget }
        catch AIChatZIP.Failure.timeout { throw AIChatToolError.timeout }
        catch { throw AIChatToolError.executionFailed }
    }
}
