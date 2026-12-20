import AppKit
import Combine
import Foundation
import ServiceManagement

@MainActor
final class RunnerStore: ObservableObject {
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

    init(persistence: RunnerPersistence = RunnerPersistence()) {
        self.persistence = persistence
        do {
            let library = try persistence.load()
            taskGroups = library.taskGroups
            tasks = library.tasks.map(taskWithValidGroup)
            servers = library.servers
            managedLocalServices = library.managedServices
            snapshots = Dictionary(uniqueKeysWithValues: library.tasks.map { ($0.id, RunnerTaskSnapshot(id: $0.id)) })
        } catch {
            presentedError = RunnerPresentedError(error)
        }
    }

    deinit { metricsTask?.cancel() }

    var runningCount: Int {
        snapshots.values.filter { $0.state.isActive }.count
    }

    var cpuPercent: Double { snapshots.values.reduce(0) { $0 + $1.cpuPercent } }
    var memoryBytes: UInt64 { snapshots.values.reduce(0) { $0 + $1.memoryBytes } }
    var memoryPercent: Double {
        guard ProcessInfo.processInfo.physicalMemory > 0 else { return 0 }
        return Double(memoryBytes) / Double(ProcessInfo.processInfo.physicalMemory) * 100
    }

    func bootstrap() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        startMetricsUpdates()
        await refreshLocalServices()
        await discover()
        for task in tasks where task.launchMode == .login {
            start(task.id)
        }
    }

    func add(_ task: RunnerTask) {
        tasks.append(taskWithValidGroup(task))
        snapshots[task.id] = RunnerTaskSnapshot(id: task.id)
        save()
        if task.launchMode == .login { enableLoginItem() }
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
        guard let index = tasks.firstIndex(where: { $0.id == task.id }) else { return }
        tasks[index] = taskWithValidGroup(task)
        save()
        if task.launchMode == .login { enableLoginItem() }
    }

    func delete(_ id: UUID) {
        guard snapshots[id]?.state != .running, snapshots[id]?.state != .paused else {
            present(RunnerError.processFailed("请先停止任务，再将它删除。"))
            return
        }
        pendingRestarts[id] = nil
        tasks.removeAll { $0.id == id }
        snapshots[id] = nil
        save()
    }

    func toggleFavorite(_ id: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[index].isFavorite.toggle()
        save()
    }

    func taskSections(favoritesOnly: Bool) -> [RunnerTaskSection] {
        let filtering = favoritesOnly && tasks.contains(where: \.isFavorite)
        let visible = filtering ? tasks.filter(\.isFavorite) : tasks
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

    private func startApproved(_ id: UUID, matching expected: RunnerApprovedDirectory?) throws {
        guard !isStopping(id) else { throw RunnerError.processFailed("任务正在停止或等待重启。") }
        guard processes[id] == nil else { throw RunnerError.processFailed("任务已在运行。") }
        let task = try uniqueTask(id)
        try launch(task) { url in
            let current = try RunnerApprovedDirectory(savedPath: task.workingDirectoryPath, resolvedURL: url)
            if let expected, current != expected { throw RunnerError.accessExpired }
        }
    }

    private func uniqueTask(_ id: UUID) throws -> RunnerTask {
        let matches = tasks.filter { $0.id == id }
        guard matches.count == 1, let task = matches.first else { throw RunnerError.invalidTask }
        return task
    }

    private func validateLaunch(_ task: RunnerTask) throws {
        guard !task.name.trimmingCharacters(in: .whitespaces).isEmpty,
              !task.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RunnerError.invalidTask
        }
    }

    private func launch(_ task: RunnerTask, verifyDirectory: (URL) throws -> Void = { _ in }) throws {
        try validateLaunch(task)
        let id = task.id
        busyPortByTask[id] = nil
        snapshots[id, default: RunnerTaskSnapshot(id: id)].state = .starting
        appendLog(id, "正在启动“\(task.name)”…", isError: false)

        do {
            let directoryURL = try resolvedDirectory(for: task)
            let hasAccess = directoryURL.startAccessingSecurityScopedResource()
            let process = Process()
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            // Login profiles may change directory or replace PATH before the command runs.
            let command = """
            builtin cd -- "$1" || exit $?
            shift
            export PATH="$PATH:$PWD"
            \(task.command)
            """
            process.arguments = ["-l", "-c", command, "inchspace-runner", directoryURL.path]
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
                outputPipe: outputPipe,
                errorPipe: errorPipe,
                securityScopedURL: hasAccess ? directoryURL : nil
            )
            processes[id] = managed
            process.terminationHandler = { [weak self] process in
                Task { @MainActor [weak self] in
                    await self?.processDidExit(task, code: process.terminationStatus)
                }
            }
            try verifyDirectory(directoryURL)
            try process.run()
            // Each stream has one reader. Wait for both to reach EOF before publishing the exit status.
            managed.outputTask = readOutput(from: outputPipe, id: id, isError: false)
            managed.errorTask = readOutput(from: errorPipe, id: id, isError: true)
            snapshots[id]?.state = .running
            snapshots[id]?.pid = process.processIdentifier
            snapshots[id]?.startedAt = Date()
            snapshots[id]?.lastExitCode = nil
            appendLog(id, "任务已开始运行。", isError: false)
            notifyTaskStarted(task)
        } catch {
            processes[id]?.finishAccess()
            processes[id] = nil
            snapshots[id]?.state = .failed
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
        requestTermination(id, logStop: true)
    }

    private func requestTermination(_ id: UUID, logStop: Bool = false) {
        guard let managed = processes[id], managed.process.isRunning else { return }
        let wasPaused = !managed.stopRequested && snapshots[id]?.state == .paused
        managed.stopRequested = true
        if logStop { appendLog(id, "正在停止任务…", isError: false) }
        managed.process.terminate()
        // A suspended process may need to run its TERM handler before it can exit.
        if wasPaused && managed.process.isRunning { _ = managed.process.resume() }
    }

    func restart(_ id: UUID) {
        guard processes[id] != nil else {
            start(id)
            return
        }
        pendingRestarts[id] = tasks.first { $0.id == id }.map { PendingRestart(task: $0, directory: nil) }
        requestTermination(id)
    }

    func restartApproved(_ id: UUID) throws {
        guard let managed = processes[id], managed.process.isRunning, !managed.stopRequested else {
            throw RunnerError.processFailed("当前没有可重启的运行任务。")
        }
        let task = try uniqueTask(id)
        try validateLaunch(task)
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
            snapshots[id]?.state = .paused
            appendLog(id, "任务已暂停。", isError: false)
        }
    }

    func clearLogs(_ id: UUID) { snapshots[id]?.logs.removeAll() }

    func refreshLocalServices() async {
        do {
            let result = try await localServiceManager.services(including: managedLocalServices)
            localServices = result.0
            discoverableLocalServices = result.1
        }
        catch { present(error) }
    }

    func addManagedService(_ service: RunnerManagedService) {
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
        servers.append(server)
        save()
    }

    func deleteServer(_ id: UUID) {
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
            let handle = pipe.fileHandleForReading
            var pending = Data()
            while true {
                // An idle pipe must not block other tasks' stdout or stderr readers.
                let chunk: Data = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(returning: handle.availableData)
                    }
                }
                pending.append(chunk)
                let end: Data.Index
                if let newline = pending.lastIndex(where: { $0 == 10 || $0 == 13 }) {
                    end = pending.index(after: newline)
                } else if chunk.isEmpty || pending.count >= 16 * 1024 {
                    end = pending.endIndex
                } else {
                    continue
                }
                let output = String(decoding: pending[..<end], as: UTF8.self)
                pending.removeSubrange(..<end)
                await self?.appendOutput(id, output, isError: isError)
                if chunk.isEmpty { break }
            }
        }
    }

    private func appendOutput(_ id: UUID, _ output: String, isError: Bool) {
        for line in output.split(whereSeparator: \Character.isNewline) {
            let message = String(line)
            if snapshots[id]?.detectedWebURL == nil, let url = RunnerWebAddress.detectedURL(in: message) {
                snapshots[id]?.detectedWebURL = url
                notifyServiceReady(id, url: url, sink: .shared)
            }
            if PetAlertSink.shared.isEnabled(.portConflict), busyPortByTask[id] == nil,
               let port = PetDeveloperSignals.portConflict(message, configured: tasks.first(where: { $0.id == id })?.port) {
                busyPortByTask[id] = port
            }
            appendLog(id, message, isError: isError)
        }
    }

    private func appendLog(_ id: UUID, _ message: String, isError: Bool) {
        snapshots[id, default: RunnerTaskSnapshot(id: id)].logs.append(
            RunnerLogEntry(timestamp: Date(), message: message, isError: isError)
        )
        if let count = snapshots[id]?.logs.count, count > 4_000 {
            snapshots[id]?.logs.removeFirst(count - 4_000)
        }
    }

    private func processDidExit(_ task: RunnerTask, code: Int32) async {
        let id = task.id
        guard let managed = processes[id] else { return }
        await managed.outputTask?.value
        await managed.errorTask?.value
        processes[id] = nil
        managed.finishAccess()
        snapshots[id]?.pid = nil
        snapshots[id]?.cpuPercent = 0
        snapshots[id]?.memoryBytes = 0
        snapshots[id]?.lastExitCode = code
        snapshots[id]?.detectedWebURL = nil
        let failed = code != 0 && !managed.stopRequested
        snapshots[id]?.state = failed ? .failed : .stopped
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

    private func startMetricsUpdates() {
        metricsTask?.cancel()
        metricsTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshMetrics()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func refreshMetrics() async {
        let ids = processes.mapValues { $0.process.processIdentifier }
        guard !ids.isEmpty else { return }
        let pidList = ids.values.map(String.init).joined(separator: ",")
        guard let result = try? await RunnerCommandExecutor.run(
            executable: "/bin/ps", arguments: ["-o", "pid=,%cpu=,rss=", "-p", pidList]
        ) else { return }
        var metrics: [Int32: (Double, UInt64)] = [:]
        for row in result.output.split(separator: "\n") {
            let columns = row.split(whereSeparator: \Character.isWhitespace)
            guard columns.count >= 3, let pid = Int32(columns[0]), let cpu = Double(columns[1]), let rss = UInt64(columns[2]) else { continue }
            metrics[pid] = (cpu, rss * 1024)
        }
        for (id, pid) in ids {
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
        try persistence.save(updated)
        taskGroups = updated.taskGroups
        tasks = updated.tasks
    }

    private func save() {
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
    let outputPipe: Pipe
    let errorPipe: Pipe
    let securityScopedURL: URL?
    var outputTask: Task<Void, Never>?
    var errorTask: Task<Void, Never>?
    var stopRequested = false

    init(process: Process, outputPipe: Pipe, errorPipe: Pipe, securityScopedURL: URL?) {
        self.process = process
        self.outputPipe = outputPipe
        self.errorPipe = errorPipe
        self.securityScopedURL = securityScopedURL
    }

    func finishAccess() { securityScopedURL?.stopAccessingSecurityScopedResource() }
}
