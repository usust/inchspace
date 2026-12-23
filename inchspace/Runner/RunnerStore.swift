import AppKit
import Combine
import Darwin
import Foundation
import ServiceManagement

/// The identity and display details of one process at launch, independent of later task edits.
struct ProjectCommandRun: Identifiable, Equatable {
    let id: UUID
    let taskID: UUID
    let name: String
    let launchMode: RunnerLaunchMode
}

@MainActor
final class RunnerStore: ObservableObject {
    weak var pythonStore: PythonEnvironmentStore?
    @Published private(set) var history = RunnerHistory()
    @Published private(set) var historyError: String?
    private(set) var historyUnreadable = false
    @Published private(set) var tasks: [RunnerTask] = []
    @Published private(set) var taskGroups: [RunnerTaskGroup] = []
    @Published private(set) var snapshots: [UUID: RunnerTaskSnapshot] = [:]
    @Published private(set) var localServices: [RunnerService] = []
    @Published private(set) var discoverableLocalServices: [RunnerService] = []
    @Published private(set) var managedLocalServices: [RunnerManagedService] = []
    @Published private(set) var remoteServices: [UUID: [RunnerService]] = [:]
    @Published private(set) var servers: [RunnerServer] = []
    @Published private(set) var discoveries: [RunnerDiscovery] = []
    @Published private(set) var isDiscovering = false
    @Published private(set) var busyServiceIDs: Set<String> = []
    @Published var presentedError: RunnerPresentedError?
    @Published var requestedLogTaskID: UUID?
    @Published var requestedLocalServiceID: String?
    @Published var requestedServiceLog: ServiceLogPresentation?
    private(set) var serviceAttempts: [String: UUID] = [:]

    private let persistence: RunnerPersistence
    private(set) var loadError: RunnerError?
    private let terminationGrace: Duration
    private let localServiceManager = LocalRunnerServiceManager()
    private var processes: [UUID: ManagedRunnerProcess] = [:]
    // The same request remains cancellable while the old process exits and during the restart delay.
    private struct PendingRestart {
        let token = UUID()
        let task: RunnerTask
        let directory: RunnerApprovedDirectory?
    }
    private var pendingRestarts: [UUID: PendingRestart] = [:]
    private var metricsTask: Task<Void, Never>?
    private var busyPortByTask: [UUID: Int] = [:]
    private var hasBootstrapped = false
    private var terminating = false

    init(persistence: RunnerPersistence = RunnerPersistence(), terminationGrace: Duration = .seconds(5)) {
        self.persistence = persistence
        self.terminationGrace = terminationGrace
        do {
            let library = try persistence.load()
            taskGroups = library.taskGroups
            tasks = library.tasks.map(taskWithValidGroup)
            servers = library.servers
            managedLocalServices = library.managedServices
            snapshots = Dictionary(uniqueKeysWithValues: library.tasks.map { ($0.id, RunnerTaskSnapshot(id: $0.id)) })
            do { history = try RunnerHistory.load(from: persistence.historyURL, taskIDs: Set(snapshots.keys)) }
            catch {
                historyUnreadable = true
                historyError = "无法读取运行历史，已保留原文件。可在修复后重新打开应用，或选择「全部任务」并重置全部历史。"
            }
        } catch {
            let failure = RunnerError.processFailed("无法读取任务库，已保留原文件。请检查权限或恢复配置后重新打开应用。\n\(error.localizedDescription)")
            loadError = failure
            presentedError = RunnerPresentedError(failure)
        }
    }

    deinit { metricsTask?.cancel() }

    var runningCount: Int {
        snapshots.values.filter { $0.state == .running }.count
    }

    func statusSummary(for items: [RunnerTask]) -> String {
        let counts = Dictionary(grouping: items, by: { snapshots[$0.id]?.state ?? .stopped })
        var parts = ["\(items.count) 项任务", "\(counts[.running]?.count ?? 0) 项运行中"]
        for state: RunnerTaskState in [.starting, .paused, .failed] {
            if let count = counts[state]?.count { parts.append("\(count) 项\(state.title)") }
        }
        return parts.joined(separator: " · ")
    }

    @discardableResult
    private func persistHistory(_ value: RunnerHistory, reset: Bool = false) -> Bool {
        guard !historyUnreadable || reset else { return false }
        do {
            let url = persistence.historyURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PrivateFile.writeAtomically(JSONEncoder().encode(value), to: url)
            history = value
            historyError = nil
            historyUnreadable = false
            return true
        } catch {
            historyError = "无法写入运行历史，请检查目录权限和可用空间。"
            return false
        }
    }

    func retainOutput(_ keep: Bool, for id: UUID) {
        guard tasks.contains(where: { $0.id == id }) else { return }
        var value = history
        value.retainOutput(keep, for: id)
        if persistHistory(value), !keep { processes[id]?.tail = nil }
    }

    @discardableResult
    func clearHistory(_ id: UUID? = nil) -> Bool {
        var value = history
        value.clear(id)
        guard persistHistory(value, reset: id == nil) else { return false }
        for (taskID, process) in processes where id == nil || taskID == id { process.tail = nil }
        return true
    }

    private func finishRun(_ id: UUID, result: RunnerRun.Result, code: Int32?, output: String? = nil, attemptedAt: Date? = nil) {
        guard let start = snapshots[id]?.startedAt ?? attemptedAt else { return }
        let end = Date()
        snapshots[id]?.finishedAt = end
        snapshots[id]?.lastExitCode = code
        var value = history
        value.record(RunnerRun(taskID: id, startedAt: start, finishedAt: end, exitCode: code, result: result, output: output))
        persistHistory(value)
    }

    var cpuPercent: Double { snapshots.values.reduce(0) { $0 + $1.cpuPercent } }
    var memoryBytes: UInt64 { snapshots.values.reduce(0) { $0 + $1.memoryBytes } }
    var memoryPercent: Double {
        guard ProcessInfo.processInfo.physicalMemory > 0 else { return 0 }
        return Double(memoryBytes) / Double(ProcessInfo.processInfo.physicalMemory) * 100
    }

    func bootstrap() async {
        guard !hasBootstrapped, !terminating, !Task.isCancelled else { return }
        hasBootstrapped = true
        updateMetricsSchedule()
        await refreshLocalServices()
        guard !terminating, !Task.isCancelled else { return }
        await discover()
        guard !terminating, !Task.isCancelled else { return }
        for task in tasks where task.launchMode == .login {
            start(task.id)
        }
    }

    var temporaryRunCount: Int {
        processes.values.filter { $0.launchMode == .temporary && $0.isRunning }.count
    }

    /// Only a temporary run belongs to this app session. Keep the mode it started with,
    /// even if the user changed the next run's configuration while it was active.
    func prepareForTermination(timeout: Duration = .seconds(7)) async {
        terminating = true
        metricsTask?.cancel()
        let temporary = processes.filter { $0.value.launchMode == .temporary }.map(\.key)
        for (id, restart) in pendingRestarts where restart.task.launchMode == .temporary {
            pendingRestarts[id] = nil
        }
        for id in temporary { stop(id) }
        let deadline = ContinuousClock.now + timeout
        while temporary.contains(where: { processes[$0] != nil }) && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { break }
        }
        for id in temporary {
            guard let managed = processes[id], managed.isRunning else { continue }
            managed.signal(SIGKILL)
        }
    }

    /// Persist before publishing. A failed save must leave the editor open and the old launch settings intact.
    func saveTask(_ task: RunnerTask, editing: Bool) throws {
        if let loadError { throw loadError }
        var value = library
        if editing {
            guard let index = tasks.firstIndex(where: { $0.id == task.id }) else {
                throw RunnerError.processFailed("该任务已移除，无法覆盖保存。")
            }
            value.tasks[index] = taskWithValidGroup(task)
        } else {
            guard snapshots[task.id] == nil else { throw RunnerError.processFailed("该任务已存在。") }
            value.tasks.append(taskWithValidGroup(task))
        }
        try persistence.save(value)
        if !editing { snapshots[task.id] = RunnerTaskSnapshot(id: task.id) }
        tasks = value.tasks
        if task.launchMode == .login { enableLoginItem() }
    }

    func add(_ task: RunnerTask) {
        do { try saveTask(task, editing: false) } catch { present(error) }
    }

    func duplicate(_ task: RunnerTask) {
        var copy = task
        copy.id = UUID()
        copy.createdAt = Date()
        copy.name += " 副本"
        add(copy)
    }

    func revealDirectory(for task: RunnerTask) {
        do {
            let url = try resolvedDirectory(for: task)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch { present(error) }
    }

    func update(_ task: RunnerTask) {
        do { try saveTask(task, editing: true) } catch { present(error) }
    }

    /// A metadata edit must never register this app as a login item, even for a
    /// task whose existing launch mode is `.login`. Keep its launch recipe intact.
    func saveTaskMetadata(id: UUID, name: String, favorite: Bool, groupID: UUID?, port: Int?) throws {
        guard !terminating, let index = tasks.firstIndex(where: { $0.id == id }),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              groupID == nil || taskGroups.contains(where: { $0.id == groupID }),
              port.map({ (1...65535).contains($0) }) ?? true,
              tasks[index].webURL == nil || tasks[index].port == port else { throw RunnerError.invalidTask }
        var updated = library
        updated.tasks[index].name = name
        updated.tasks[index].isFavorite = favorite
        updated.tasks[index].groupID = groupID
        updated.tasks[index].port = port
        try saveGrouping(updated)
    }

    func delete(_ id: UUID) {
        guard snapshots[id]?.state.isActive != true, !isStopping(id) else {
            present(RunnerError.processFailed("请先停止任务，再将它删除。"))
            return
        }
        var updated = library
        updated.tasks.removeAll { $0.id == id }
        do { try saveGrouping(updated) } catch { present(error); return }
        pendingRestarts[id] = nil
        snapshots[id] = nil
        if history.retaining.contains(id) || !history.runs(id).isEmpty {
            var value = history
            value.retainOutput(false, for: id)
            value.clear(id)
            persistHistory(value)
        }
    }

    func toggleFavorite(_ id: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[index].isFavorite.toggle()
        save()
    }

    func taskSections(favoritesOnly: Bool, including revealedID: UUID? = nil) -> [RunnerTaskSection] {
        let filtering = favoritesOnly && tasks.contains(where: \.isFavorite)
        let visible = filtering ? tasks.filter { $0.isFavorite || $0.id == revealedID } : tasks
        let grouped = Dictionary(grouping: visible, by: \.groupID)
        var sections = taskGroups.compactMap { group -> RunnerTaskSection? in
            let members = grouped[group.id] ?? []
            guard !filtering || !members.isEmpty else { return nil }
            return RunnerTaskSection(group: group, tasks: members)
        }
        if let ungrouped = grouped[nil] {
            sections.append(RunnerTaskSection(group: nil, tasks: ungrouped))
        }
        return sections
    }

    func saveGroup(_ draft: RunnerGroupDraft) throws {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw RunnerError.invalidGroup("请输入分组名称。") }
        guard name != RunnerTaskGroup.ungroupedName,
              !taskGroups.contains(where: { $0.id != draft.groupID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            throw RunnerError.invalidGroup("分组名称已被使用，请换一个名称。")
        }

        var updated = library
        let group = RunnerTaskGroup(id: draft.groupID ?? UUID(), name: name)
        if draft.groupID == nil {
            updated.taskGroups.append(group)
        } else if let index = updated.taskGroups.firstIndex(where: { $0.id == group.id }) {
            updated.taskGroups[index] = group
        } else {
            throw RunnerError.invalidGroup("该分组已删除。")
        }
        for index in updated.tasks.indices {
            if draft.taskIDs.contains(updated.tasks[index].id) {
                updated.tasks[index].groupID = group.id
            } else if updated.tasks[index].groupID == group.id {
                updated.tasks[index].groupID = nil
            }
        }
        try saveGrouping(updated)
    }

    func deleteGroup(_ id: UUID) {
        var updated = library
        updated.taskGroups.removeAll { $0.id == id }
        for index in updated.tasks.indices where updated.tasks[index].groupID == id {
            updated.tasks[index].groupID = nil
        }
        do { try saveGrouping(updated) } catch { present(error) }
    }

    func removeEmptyGroup(_ id: UUID) throws {
        guard taskGroups.contains(where: { $0.id == id }), !tasks.contains(where: { $0.groupID == id }) else {
            throw RunnerError.invalidGroup("请选择仍然存在的空分组。")
        }
        var updated = library
        updated.taskGroups.removeAll { $0.id == id }
        try saveGrouping(updated)
    }

    func moveTask(_ id: UUID, to groupID: UUID?) {
        guard let index = tasks.firstIndex(where: { $0.id == id }), tasks[index].groupID != groupID else { return }
        guard groupID == nil || taskGroups.contains(where: { $0.id == groupID }) else {
            present(RunnerError.invalidGroup("目标分组已删除。"))
            return
        }
        var updated = library
        updated.tasks[index].groupID = groupID
        do { try saveGrouping(updated) } catch { present(error) }
    }

    private func taskWithValidGroup(_ task: RunnerTask) -> RunnerTask {
        guard let id = task.groupID, !taskGroups.contains(where: { $0.id == id }) else { return task }
        var ungrouped = task
        ungrouped.groupID = nil
        return ungrouped
    }

    func start(_ id: UUID) {
        guard processes[id] == nil, let task = tasks.first(where: { $0.id == id }) else { return }
        pendingRestarts[id] = nil
        do { try launch(task) } catch { present(error) }
    }

    func startApproved(_ id: UUID) throws {
        try startApproved(id, matching: nil)
    }

    func startForProject(_ task: RunnerTask, projectID: UUID) throws {
        guard !terminating else { throw RunnerError.processFailed("应用正在退出，无法启动项目。") }
        try startApproved(task.id, matching: nil, project: (projectID, task))
    }

    private func startApproved(_ id: UUID, matching expected: RunnerApprovedDirectory?,
                               project: (id: UUID, task: RunnerTask)? = nil) throws {
        guard !isStopping(id) else { throw RunnerError.processFailed("任务正在停止或等待重启。") }
        guard processes[id] == nil else { throw RunnerError.processFailed("任务已在运行。") }
        let task = try uniqueTask(id)
        if let project, task != project.task { throw ProjectError.changed }
        try launch(task, projectID: project?.id) { url in
            let current = try RunnerApprovedDirectory(savedPath: task.workingDirectoryPath, resolvedURL: url)
            if let expected, current != expected { throw RunnerError.accessExpired }
        }
    }

    private func projectRun(_ taskID: UUID, for projectID: UUID) -> ProjectCommandRun? {
        guard pendingRestarts[taskID] == nil, let project = processes[taskID]?.project,
              project.id == projectID else { return nil }
        return project.run
    }

    func hasProjectRun(_ projectID: UUID) -> Bool {
        processes.keys.contains { projectRun($0, for: projectID) != nil }
    }

    func projectRuns(for projectID: UUID) -> [ProjectCommandRun] {
        tasks.compactMap { projectRun($0.id, for: projectID) }
    }

    /// A manual restart detaches ownership, but its new background run can still depend on Docker at quit.
    func hasPersistentRun(_ taskID: UUID) -> Bool {
        if let restart = pendingRestarts[taskID], restart.task.launchMode != .temporary { return true }
        guard let process = processes[taskID] else { return false }
        return process.launchMode != .temporary && process.isRunning
    }

    /// Wait for the reviewed runs to leave the process table. A separate restart owns its replacement.
    func stopProjectRuns(_ runs: [ProjectCommandRun], projectID: UUID, timeout: Duration = .seconds(7)) async -> Bool {
        func current(_ run: ProjectCommandRun) -> Bool { projectRun(run.taskID, for: projectID) == run }
        for run in runs where current(run) { requestTermination(run.taskID) }
        let deadline = ContinuousClock.now + timeout
        while runs.contains(where: current) {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(until: min(.now + .milliseconds(25), deadline), clock: .continuous) }
            catch { return false }
        }
        return true
    }

    private func uniqueTask(_ id: UUID) throws -> RunnerTask {
        let matches = tasks.filter { $0.id == id }
        guard matches.count == 1, let task = matches.first else { throw RunnerError.invalidTask }
        return task
    }

    private func validateLaunch(_ task: RunnerTask) throws {
        guard !terminating || task.launchMode != .temporary else { throw RunnerError.processFailed("应用正在退出，无法启动临时任务。") }
        guard !task.name.trimmingCharacters(in: .whitespaces).isEmpty,
              !task.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RunnerError.invalidTask
        }
    }

    func pythonEnvironment(for task: RunnerTask) throws -> PythonEnvironment? {
        guard let id = task.pythonEnvironmentID else { return nil }
        guard let environment = pythonStore?.environments.first(where: { $0.id == id }) else {
            throw RunnerError.processFailed("绑定的 Python 环境已移除，请编辑任务重新选择环境。")
        }
        var resolved = environment
        // An environment's own default working directory is irrelevant to the task's working directory.
        resolved.workingDirectory = environment.path
        guard task.pythonEnvironmentPath == nil || environment.path == task.pythonEnvironmentPath,
              !environment.path.contains(":"), (try? PythonEnvironmentService.validate(resolved)) != nil else {
            throw RunnerError.processFailed("绑定的 Python 环境目录已更改或不可用，请检查环境并重新选择。")
        }
        return environment
    }

    private func launch(_ task: RunnerTask, projectID: UUID? = nil, verifyDirectory: (URL) throws -> Void = { _ in }) throws {
        try validateLaunch(task)
        let id = task.id
        busyPortByTask[id] = nil
        snapshots[id, default: RunnerTaskSnapshot(id: id)].state = .starting
        let attemptedAt = Date()
        snapshots[id]?.startedAt = nil
        snapshots[id]?.finishedAt = nil
        snapshots[id]?.lastExitCode = nil
        appendLog(id, "正在启动“\(task.name)”…", isError: false)

        do {
            let python = try pythonEnvironment(for: task)
            let directoryURL = try resolvedDirectory(for: task)
            let hasAccess = directoryURL.startAccessingSecurityScopedResource()
            let process = Process()
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            // Login profiles may change directory or replace PATH before the command runs.
            let activate = python == nil ? "" : """
            export VIRTUAL_ENV="$1"
            shift
            unset PYTHONHOME
            export PATH="$VIRTUAL_ENV/bin:$PATH"
            [[ -x "$VIRTUAL_ENV/bin/python" ]] || exit 126
            """
            let command = """
            builtin cd -- "$1" || exit $?
            shift
            export PATH="$PATH:$PWD"
            \(activate)
            \(task.command)
            """
            process.arguments = ["-l", "-c", command, "inchspace-runner", directoryURL.path] + (python.map { [$0.path] } ?? [])
            process.currentDirectoryURL = directoryURL
            var environment = AppEnvironmentStore.shared.environment()
            environment["PATH"] = environment["PATH"].flatMap { $0.isEmpty ? nil : $0 }
                ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            task.environment.forEach { variable in
                if !variable.key.isEmpty { environment[variable.key] = variable.value }
            }
            process.environment = environment
            process.standardOutput = outputPipe
            process.standardError = errorPipe

            let managed = ManagedRunnerProcess(
                process: process,
                task: task,
                projectID: projectID,
                outputPipe: outputPipe,
                errorPipe: errorPipe,
                securityScopedURL: hasAccess ? directoryURL : nil
            )
            if history.retaining.contains(id) { managed.tail = RunnerOutputTail() }
            processes[id] = managed
            process.terminationHandler = { [weak self] process in
                Task { @MainActor [weak self] in
                    await self?.processDidExit(task, code: process.terminationStatus)
                }
            }
            try verifyDirectory(directoryURL)
            try process.run()
            managed.group = OwnedProcessGroup(process)
            managed.outputTask = readOutput(from: outputPipe, id: id, isError: false)
            managed.errorTask = readOutput(from: errorPipe, id: id, isError: true)
            snapshots[id]?.state = .running
            snapshots[id]?.pid = process.processIdentifier
            snapshots[id]?.startedAt = Date()
            snapshots[id]?.lastExitCode = nil
            appendLog(id, "任务已开始运行。", isError: false)
            updateMetricsSchedule()
            notifyTaskStarted(task)
        } catch {
            processes[id]?.finishAccess()
            processes[id] = nil
            snapshots[id]?.state = .failed
            finishRun(id, result: .launchFailed, code: nil, attemptedAt: attemptedAt)
            appendLog(id, error.localizedDescription, isError: true)
            notifyTaskEnded(task, failed: true, sink: .shared)
            throw (error as? RunnerError) ?? RunnerError.processFailed(error.localizedDescription)
        }
    }

    func isStopping(_ id: UUID) -> Bool {
        processes[id]?.stopRequested == true || pendingRestarts[id] != nil
    }

    func stop(_ id: UUID) {
        pendingRestarts[id] = nil
        requestTermination(id)
    }

    private func requestTermination(_ id: UUID) {
        guard let managed = processes[id], !managed.stopRequested, managed.isRunning else { return }
        managed.stopRequested = true
        if snapshots[id]?.state == .paused, managed.process.isRunning { _ = managed.process.resume() }
        managed.signal(SIGTERM)
        let deadline = ContinuousClock.now + terminationGrace
        appendLog(id, "正在停止任务，若 \(terminationGrace.components.seconds) 秒内未退出将强制结束。", isError: false)
        updateMetricsSchedule()
        managed.terminationTask = Task { [weak self, weak managed] in
            while let managed, managed.isRunning {
                if ContinuousClock.now >= deadline {
                    managed.signal(SIGKILL)
                    self?.appendLog(id, "任务未及时响应，已请求强制结束。", isError: false)
                    return
                }
                do { try await Task.sleep(until: min(.now + .milliseconds(100), deadline), clock: .continuous) }
                catch { return }
            }
        }
    }

    func restart(_ id: UUID) {
        guard processes[id] != nil else {
            start(id)
            return
        }
        guard let task = tasks.first(where: { $0.id == id }) else { return }
        do { _ = try pythonEnvironment(for: task) } catch { present(error); return }
        pendingRestarts[id] = PendingRestart(task: task, directory: nil)
        requestTermination(id)
    }

    func restartApproved(_ id: UUID) throws {
        guard let managed = processes[id], managed.process.isRunning, !managed.stopRequested else {
            throw RunnerError.processFailed("当前没有可重启的运行任务。")
        }
        let task = try uniqueTask(id)
        try validateLaunch(task)
        _ = try pythonEnvironment(for: task)
        // Refuse a moved project before interrupting the user's running process.
        let url = try resolvedDirectory(for: task)
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let directory = try RunnerApprovedDirectory(savedPath: task.workingDirectoryPath, resolvedURL: url)
        pendingRestarts[id] = PendingRestart(task: task, directory: directory)
        requestTermination(id)
    }

    func togglePause(_ id: UUID) {
        guard !isStopping(id), let managed = processes[id], managed.process.isRunning else { return }
        if snapshots[id]?.state == .paused {
            if managed.process.resume() {
                snapshots[id]?.state = .running
                appendLog(id, "任务已继续。", isError: false)
            }
        } else if managed.process.suspend() {
            snapshots[id]?.markPaused()
            appendLog(id, "任务已暂停。", isError: false)
        }
        updateMetricsSchedule()
    }

    func clearLogs(_ id: UUID) {
        snapshots[id]?.clearLogs()
        if processes[id]?.tail != nil { processes[id]?.tail = RunnerOutputTail() }
    }

    func refreshLocalServices() async {
        do {
            let result = try await localServiceManager.services(including: managedLocalServices)
            localServices = result.0
            discoverableLocalServices = result.1
        }
        catch { present(error) }
    }

    func addManagedService(_ service: RunnerManagedService) {
        if let loadError { present(loadError); return }
        guard !managedLocalServices.contains(where: { $0.id == service.id }) else { return }
        managedLocalServices.append(service)
        save()
        Task { await refreshLocalServices() }
    }

    func removeManagedService(_ service: RunnerService) {
        serviceAttempts[service.id] = nil
        managedLocalServices.removeAll {
            $0.identifier == service.identifier && $0.kind == service.kind && $0.isSystemService == service.isSystemService
        }
        save()
        Task { await refreshLocalServices() }
    }

    func isManaged(_ service: RunnerService) -> Bool {
        managedLocalServices.contains {
            $0.identifier == service.identifier && $0.kind == service.kind && $0.isSystemService == service.isSystemService
        }
    }

    func beginServiceAttempt(_ id: String) -> UUID {
        let token = UUID()
        serviceAttempts[id] = token
        return token
    }

    func operateLocalService(_ service: RunnerService, action: RunnerServiceAction) async {
        let attempt = beginServiceAttempt(service.id)
        busyServiceIDs.insert(service.id)
        defer { busyServiceIDs.remove(service.id) }
        do {
            switch action {
            case .start: try await localServiceManager.start(service)
            case .stop: try await localServiceManager.stop(service)
            case .restart: try await localServiceManager.restart(service)
            }
            await refreshLocalServices()
            notifyServiceEnded(service, action: action, attempt: attempt, failed: false, sink: .shared)
        } catch {
            present(error)
            notifyServiceEnded(service, action: action, attempt: attempt, failed: true, sink: .shared)
        }
    }

    func localServiceLogs(_ service: RunnerService) async -> String {
        do { return try await localServiceManager.logs(for: service) }
        catch { present(error); return error.localizedDescription }
    }

    func addServer(_ server: RunnerServer) {
        if let loadError { present(loadError); return }
        servers.append(server)
        save()
    }

    func deleteServer(_ id: UUID) {
        guard servers.contains(where: { $0.id == id }) else { return }
        RunnerServerCredentialStore.deletePassword(for: id)
        serviceAttempts = serviceAttempts.filter { !$0.key.hasPrefix("\(id):") }
        servers.removeAll { $0.id == id }
        remoteServices[id] = nil
        save()
    }

    func refreshServer(_ server: RunnerServer) async {
        do { remoteServices[server.id] = try await SystemdRunnerServiceManager(server: server).services() }
        catch { present(error) }
    }

    func operateRemoteService(_ service: RunnerService, on server: RunnerServer, action: RunnerServiceAction) async {
        let busyID = "\(server.id):\(service.id)"
        let attempt = beginServiceAttempt(busyID)
        busyServiceIDs.insert(busyID)
        defer { busyServiceIDs.remove(busyID) }
        do {
            let manager = SystemdRunnerServiceManager(server: server)
            switch action {
            case .start: try await manager.start(service)
            case .stop: try await manager.stop(service)
            case .restart: try await manager.restart(service)
            }
            await refreshServer(server)
            notifyServiceEnded(service, on: server, action: action, attempt: attempt, failed: false, sink: .shared)
        } catch {
            present(error)
            notifyServiceEnded(service, on: server, action: action, attempt: attempt, failed: true, sink: .shared)
        }
    }

    func remoteServiceLogs(_ service: RunnerService, on server: RunnerServer) async -> String {
        do { return try await SystemdRunnerServiceManager(server: server).logs(for: service) }
        catch { present(error); return error.localizedDescription }
    }

    func discover() async {
        guard !isDiscovering else { return }
        isDiscovering = true
        defer { isDiscovering = false }
        var found: [RunnerDiscovery] = []
        do {
            let services = try await localServiceManager.services()
            found += services.prefix(12).map {
                RunnerDiscovery(id: $0.id, name: $0.displayName, detail: $0.state.title, symbol: "server.rack", kind: .service)
            }
        } catch { /* Discovery remains best effort. */ }

        if let ports = try? await RunnerCommandExecutor.run(
            executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-iTCP", "-sTCP:LISTEN"]
        ) {
            let rows = ports.output.split(separator: "\n").dropFirst()
            var seen = Set<String>()
            for row in rows {
                let columns = row.split(whereSeparator: \Character.isWhitespace)
                guard columns.count >= 9 else { continue }
                let processName = String(columns[0])
                let endpoint = String(columns.last ?? "")
                let port = endpoint.split(separator: ":").last.map(String.init) ?? endpoint
                let key = "port:\(port)"
                guard seen.insert(key).inserted else { continue }
                found.append(RunnerDiscovery(id: key, name: processName, detail: "正在使用端口 \(port)", symbol: "network", kind: .port))
            }
        }
        discoveries = found
    }

    private func resolvedDirectory(for task: RunnerTask) throws -> URL {
        if let bookmark = task.workingDirectoryBookmark {
            do { return try SecurityScopedBookmarkService.resolve(bookmark) }
            catch { throw RunnerError.accessExpired }
        }
        let path = NSString(string: task.workingDirectoryPath).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw RunnerError.processFailed("工作目录不存在，请编辑任务并重新选择。")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func readOutput(from pipe: Pipe, id: UUID, isError: Bool) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self] in
            await RunnerLogBuffer.read(from: pipe) { [weak self] output in
                self?.appendOutput(id, output, isError: isError)
            }
        }
    }

    private func appendOutput(_ id: UUID, _ output: String, isError: Bool) {
        processes[id]?.tail?.append(output)
        let detectsConflict = PetAlertSink.shared.isEnabled(.portConflict)
        let configuredPort = detectsConflict ? tasks.first(where: { $0.id == id })?.port : nil
        var entries: [RunnerLogEntry] = []
        for line in output.split(whereSeparator: \Character.isNewline) {
            let message = String(line)
            if snapshots[id]?.detectedWebURL == nil, let url = RunnerWebAddress.detectedURL(in: message) {
                snapshots[id]?.detectedWebURL = url
                notifyServiceReady(id, url: url, sink: .shared)
            }
            if detectsConflict, busyPortByTask[id] == nil,
               let port = PetDeveloperSignals.portConflict(message, configured: configuredPort) {
                busyPortByTask[id] = port
            }
            entries.append(RunnerLogEntry(timestamp: Date(), message: message, isError: isError))
        }
        if !entries.isEmpty { snapshots[id]?.appendLogs(entries) }
    }

    private func appendLog(_ id: UUID, _ message: String, isError: Bool) {
        snapshots[id]?.appendLogs([RunnerLogEntry(timestamp: Date(), message: message, isError: isError)])
    }

    private func processDidExit(_ task: RunnerTask, code: Int32) async {
        let id = task.id
        guard let managed = processes[id] else { return }
        // Normally both streams drain immediately. A descendant might keep either pipe open.
        let drainTimeout = Task {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            managed.outputTask?.cancel()
            managed.errorTask?.cancel()
        }
        await managed.outputTask?.value
        await managed.errorTask?.value
        drainTimeout.cancel()
        if managed.isRunning { await managed.terminationTask?.value }
        managed.terminationTask?.cancel()
        processes[id] = nil
        updateMetricsSchedule()
        managed.finishAccess()
        snapshots[id]?.pid = nil
        snapshots[id]?.cpuPercent = 0
        snapshots[id]?.memoryBytes = 0
        snapshots[id]?.detectedWebURL = nil
        let failed = code != 0 && !managed.stopRequested
        snapshots[id]?.state = failed ? .failed : .stopped
        finishRun(id, result: managed.stopRequested ? .stopped : failed ? .failed : .completed, code: code, output: managed.tail?.text)
        appendLog(id, failed ? "任务异常结束（代码 \(code)）。" : "任务已停止。", isError: failed)
        let port = busyPortByTask.removeValue(forKey: id)
        if !managed.stopRequested {
            notifyTaskEnded(task, failed: failed, busyPort: port, sink: .shared)
        }
        if let target = pendingRestarts[id] {
            Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, pendingRestarts[id]?.token == target.token else { return }
                pendingRestarts[id] = nil
                // Never run a replacement command under an earlier restart confirmation.
                guard tasks.first(where: { $0.id == id }) == target.task, processes[id] == nil else { return }
                if let directory = target.directory {
                    do { try startApproved(id, matching: directory) } catch { present(error) }
                } else { start(id) }
            }
        }
    }

    private var runningPIDs: [UUID: Int32] {
        processes.filter { snapshots[$0.key]?.state == .running && !$0.value.stopRequested }
            .mapValues { $0.process.processIdentifier }
    }

    private func updateMetricsSchedule() {
        guard !terminating, hasBootstrapped, !runningPIDs.isEmpty else {
            metricsTask?.cancel()
            metricsTask = nil
            return
        }
        guard metricsTask == nil else { return }
        metricsTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshMetrics()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func refreshMetrics() async {
        let ids = runningPIDs
        guard !ids.isEmpty else { return }
        let pidList = ids.values.map(String.init).joined(separator: ",")
        guard let result = try? await RunnerCommandExecutor.run(
            executable: "/bin/ps", arguments: ["-o", "pid=,%cpu=,rss=", "-p", pidList]
        ), !Task.isCancelled else { return }
        var metrics: [Int32: (Double, UInt64)] = [:]
        for row in result.output.split(separator: "\n") {
            let columns = row.split(whereSeparator: \Character.isWhitespace)
            guard columns.count >= 3, let pid = Int32(columns[0]), let cpu = Double(columns[1]), let rss = UInt64(columns[2]) else { continue }
            metrics[pid] = (cpu, rss * 1024)
        }
        for (id, pid) in ids where snapshots[id]?.pid == pid && snapshots[id]?.state == .running {
            snapshots[id]?.cpuPercent = metrics[pid]?.0 ?? 0
            snapshots[id]?.memoryBytes = metrics[pid]?.1 ?? 0
        }
    }

    private func enableLoginItem() {
        do {
            if SMAppService.mainApp.status == .notRegistered { try SMAppService.mainApp.register() }
        } catch {
            present(RunnerError.processFailed("任务已保存，但无法加入登录项：\(error.localizedDescription)"))
        }
    }

    private var library: RunnerLibrary {
        RunnerLibrary(tasks: tasks, taskGroups: taskGroups, servers: servers, managedServices: managedLocalServices)
    }

    private func saveGrouping(_ updated: RunnerLibrary) throws {
        if let loadError { throw loadError }
        try persistence.save(updated)
        taskGroups = updated.taskGroups
        tasks = updated.tasks
    }

    private func save() {
        if let loadError { present(loadError); return }
        do { try persistence.save(library) }
        catch { present(error) }
    }

    private func present(_ error: Error) { presentedError = RunnerPresentedError(error) }
}

enum RunnerServiceAction: Equatable { case start, stop, restart }

struct RunnerPresentedError: Identifiable {
    let id = UUID()
    let title: String
    let message: String

    init(_ error: Error) {
        title = "无法完成操作"
        message = error.localizedDescription
    }
}

private final class ManagedRunnerProcess: @unchecked Sendable {
    let process: Process
    let launchMode: RunnerLaunchMode
    let project: (id: UUID, run: ProjectCommandRun)?
    var tail: RunnerOutputTail?
    var group: OwnedProcessGroup?
    let outputPipe: Pipe
    let errorPipe: Pipe
    let securityScopedURL: URL?
    var outputTask: Task<Void, Never>?
    var errorTask: Task<Void, Never>?
    var terminationTask: Task<Void, Never>?
    var stopRequested = false

    init(process: Process, task: RunnerTask, projectID: UUID?, outputPipe: Pipe, errorPipe: Pipe, securityScopedURL: URL?) {
        self.process = process
        launchMode = task.launchMode
        project = projectID.map { ($0, ProjectCommandRun(id: UUID(), taskID: task.id, name: task.name, launchMode: task.launchMode)) }
        self.outputPipe = outputPipe
        self.errorPipe = errorPipe
        self.securityScopedURL = securityScopedURL
    }

    func finishAccess() { securityScopedURL?.stopAccessingSecurityScopedResource() }

    var isRunning: Bool { process.isRunning || group?.isRunning == true }

    func signal(_ signal: Int32) {
        if group?.send(signal) == true { return }
        // An unverified group must never receive a signal, even if the launcher changes.
        let pid = process.processIdentifier
        if pid > 1, pid != getpid(), process.isRunning { _ = kill(pid, signal) }
    }

    deinit {
        outputTask?.cancel()
        errorTask?.cancel()
    }
}
