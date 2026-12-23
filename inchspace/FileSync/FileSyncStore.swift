import Combine
import Foundation

@MainActor
protocol FileSyncTransport: AnyObject {
    func connect(server: Server, credential: SSHCredential?) async throws -> String
    func trust(_ request: PendingHostTrust) throws
    func synchronize(_ task: FileSyncTask, to destination: URL, cancellation: CancellableProcess) async throws -> String
    func previewChanges(_ task: FileSyncTask, to destination: URL) async throws -> FileSyncPreview
    func watch(_ task: FileSyncTask, session: FileSyncWatchSession) throws -> AsyncThrowingStream<FileSyncWatchEvent, Error>
    func disconnect()
}

extension FileSyncTransport {
    // An implementation without an explicit dry run must never fall back to a real transfer.
    func previewChanges(_ task: FileSyncTask, to destination: URL) async throws -> FileSyncPreview {
        throw RemoteFileError.processFailed("当前连接不支持变更预览。")
    }
}

extension RemoteFileService: FileSyncTransport {}

@MainActor
final class FileSyncStore: ObservableObject {
    private static let unreadableTasks = "无法读取同步任务，已保留原文件。请检查文件权限或恢复配置后重新打开应用。"
    private(set) var loadFailed = false
    @Published private(set) var tasks: [FileSyncTask] = []
    @Published private(set) var running: Set<UUID> = []
    @Published private(set) var watchStatus: [UUID: String] = [:]
    @Published private(set) var watchFailures: [UUID: String] = [:]
    @Published var errorMessage: String?
    @Published var showsEditor = false
    @Published var requestedServerID: UUID?
    struct ReviewRequest: Equatable {
        let id: UUID
        let retry: Bool
    }
    @Published var requestedReview: ReviewRequest?
    var requestedRemotePath = ""
    @Published private(set) var pendingTrust: PendingHostTrust?
    private var trustTaskID: UUID?
    private var trustTarget: FileSyncTransferTarget?
    private var manager: ServerManager?
    private enum Lifecycle { case active, checkingTermination, terminating }
    @Published private var lifecycle = Lifecycle.active
    private var timer: AnyCancellable?
    private var workers: [UUID: Task<Void, Error>] = [:]
    private(set) var transferIDs: [UUID: UUID] = [:]
    private var cancellations: [UUID: CancellableProcess] = [:]
    private var watchWorkers: [UUID: Task<Void, Never>] = [:]
    private var watchSessions: [UUID: FileSyncWatchSession] = [:]
    private var watchTokens: [UUID: UUID] = [:]
    private var lastWatchSignal: [UUID: Date] = [:]
    private var retryAfter: [UUID: Date] = [:]
    private var retryCounts: [UUID: Int] = [:]
    private var needsFollowup: Set<UUID> = []
    private let fileURL: URL
    let history: FileSyncHistory
    private let alerts: PetAlertSink?
    private let transport: @MainActor (String) -> any FileSyncTransport

    init(fileURL: URL? = nil, alerts: PetAlertSink? = nil, historyRoot: URL? = nil,
         transport: @escaping @MainActor (String) -> any FileSyncTransport = { RemoteFileService(controlSuffix: $0) }) {
        self.alerts = alerts
        self.transport = transport
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("vip.lylab.inchspace/file-sync.json")
        self.history = FileSyncHistory(root: historyRoot ?? self.fileURL.deletingLastPathComponent()
            .appending(path: "SyncVersions", directoryHint: .isDirectory))
        do {
            tasks = try JSONDecoder().decode([FileSyncTask].self, from: Data(contentsOf: self.fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            // The first save creates the library. All other read failures must preserve it.
        } catch {
            loadFailed = true
            errorMessage = Self.unreadableTasks
        }
    }

    func start(manager: ServerManager) {
        guard lifecycle != .terminating, timer == nil else { return }
        self.manager = manager
        timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.tick() }
        tick()
    }

    func isReady(for manager: ServerManager) -> Bool { lifecycle == .active && self.manager === manager }

    /// Freeze new transfers before counting outstanding operations. Leave running
    /// transfers and watch streams intact while the user can still cancel Quit.
    func beginTerminationCheck() {
        guard lifecycle == .active else { return }
        lifecycle = .checkingTermination
    }

    func cancelTerminationCheck() {
        guard lifecycle == .checkingTermination else { return }
        lifecycle = .active
        // A realtime change can arrive well before the next scheduled check.
        // A still-running transfer will consume its own follow-up on completion.
        for id in needsFollowup.subtracting(running) { resumeFollowup(id) }
        tick()
    }

    /// Called only after all cancellable quit prompts have been resolved. Keep
    /// worker handles until their defers have closed streams and settled history.
    func prepareForTermination(timeout: Duration = .seconds(4)) async -> Bool {
        lifecycle = .terminating
        timer?.cancel()
        timer = nil
        needsFollowup.removeAll()
        for worker in watchWorkers.values { worker.cancel() }
        for session in watchSessions.values { session.stop() }
        watchStatus.removeAll()
        watchFailures.removeAll()
        for id in running { cancel(id) }
        let deadline = ContinuousClock.now + timeout
        while !workers.isEmpty || !watchWorkers.isEmpty {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(until: min(deadline, .now + .milliseconds(25)), clock: .continuous) }
            catch { return false }
        }
        return true
    }

    func isAwaitingTrust(_ id: UUID) -> Bool { trustTaskID == id }
    func isWatchUnavailable(_ id: UUID) -> Bool { watchFailures[id] != nil }

    /// A transient reconnect stays in the row. Only repeated failures need a global action.
    var watchFailuresForReview: [UUID: String] {
        watchFailures.filter { (retryCounts[$0.key] ?? 0) >= 2 }
    }

    private func overlapsHistory(_ path: String, task: FileSyncTask) -> Bool {
        (task.historyPolicy != nil || tasks.contains { $0.historyPolicy != nil } || FileManager.default.fileExists(atPath: history.root.path))
            && FileSyncHistory.overlaps(path, history.root.path)
    }

    func save(_ task: FileSyncTask, approved: FileSyncTransferTarget? = nil) -> Bool {
        save(task, approved: approved, restart: true)
    }

    /// Editing the existing plan must not accept a new route, start a transfer,
    /// cancel work or rebuild a watcher. The ordinary timer picks up the next plan.
    func savePlanEdit(_ task: FileSyncTask, replacing original: FileSyncTask, approved: FileSyncTransferTarget?) -> Bool {
        guard lifecycle == .active, !running.contains(task.id), !isAwaitingTrust(task.id),
              tasks.first(where: { $0.id == task.id }) == original,
              original.approvedTarget == nil || approved != nil else { return false }
        var allowed = original
        allowed.name = task.name
        allowed.interval = task.interval
        allowed.historyPolicy = task.historyPolicy
        if !original.enabled {
            allowed.mode = task.mode
            allowed.realtime?.debounceMilliseconds = task.realtime?.debounceMilliseconds ?? 800
        }
        guard allowed == task else { return false }
        return save(task, approved: approved, restart: false)
    }

    private func save(_ task: FileSyncTask, approved: FileSyncTransferTarget?, restart: Bool) -> Bool {
        guard lifecycle != .terminating else { return false }
        if let error = task.validationError { errorMessage = error; return false }
        if overlapsHistory(task.localPath, task: task) || tasks.contains(where: { $0.id != task.id && overlapsHistory($0.localPath, task: task) }) {
            errorMessage = "历史版本需要独立存储，请选择与本机历史目录互不嵌套的同步目录。"; return false
        }
        if tasks.contains(where: { $0.id != task.id && Self.overlaps($0.localPath, task.localPath) }) {
            errorMessage = "保存目录不能与其他同步任务相同或互相嵌套。"; return false
        }
        // A manual edit explicitly selects the new configuration. Only an approved
        // automatic resume must keep checking the same target after an app restart.
        var task = task
        task.approvedTarget = approved
        var updated = tasks
        if let index = updated.firstIndex(where: { $0.id == task.id }) {
            let current = updated[index]
            // An automatic pull may have completed while the editor was open.
            if current.serverID == task.serverID, current.localPath == task.localPath, current.remotePath == task.remotePath,
               (current.lastAttempt ?? .distantPast) >= (task.lastAttempt ?? .distantPast) {
                task.lastAttempt = current.lastAttempt
                task.lastSuccess = current.lastSuccess
                task.log = current.log
                task.lastDuration = current.lastDuration
                task.lastChangeCount = current.lastChangeCount
            }
            updated[index] = task
        }
        else { updated.append(task) }
        guard persist(updated) else { return false }
        guard restart else { return true }
        // An editor may remain open while a remote event starts a transfer.
        // Stop that transfer before applying new directory or deletion settings.
        cancel(task.id)
        stopWatching(task.id)
        if trustTaskID == task.id { dismissTrust() }
        retryAfter[task.id] = nil; retryCounts[task.id] = nil
        // Editing one schedule must not start other pending transfers.
        tick(task)
        return true
    }

    static func overlaps(_ first: String, _ second: String) -> Bool {
        let a = URL(fileURLWithPath: first).resolvingSymlinksInPath().standardizedFileURL.path
        let b = URL(fileURLWithPath: second).resolvingSymlinksInPath().standardizedFileURL.path
        return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    func toggle(_ task: FileSyncTask) {
        var updated = task
        updated.enabled.toggle()
        if save(updated), !updated.enabled { cancel(task.id) }
    }

    @discardableResult func delete(_ task: FileSyncTask) -> Bool {
        guard lifecycle != .terminating else { return false }
        guard persist(tasks.filter { $0.id != task.id }) else { return false }
        stopWatching(task.id)
        cancel(task.id)
        retryAfter[task.id] = nil; retryCounts[task.id] = nil
        if trustTaskID == task.id { dismissTrust() }
        return true
    }

    enum BatchAction {
        case sync, pause, enable, delete
        var title: String {
            switch self { case .sync: "立即同步"; case .pause: "暂停自动同步"; case .enable: "启用自动同步"; case .delete: "删除同步任务" }
        }
    }

    func perform(_ action: BatchAction, id: UUID) async throws {
        guard var task = tasks.first(where: { $0.id == id }) else { throw AppBatchSkip("任务已移除") }
        switch action {
        case .sync:
            guard !running.contains(id) else { throw AppBatchSkip("\(task.name) · 正在同步") }
            guard let worker = run(id) else { throw ServerPresentedError("\(task.name) · 同步服务尚未就绪") }
            do { try await worker.value } catch { throw ServerPresentedError("\(task.name) · \(error.localizedDescription)") }
        case .pause, .enable:
            let enabled = action == .enable
            guard enabled != task.enabled else { return }
            task.enabled = enabled
            guard save(task) else { throw ServerPresentedError("\(task.name) · \(errorMessage ?? "保存失败")") }
        case .delete:
            guard delete(task) else { throw ServerPresentedError("\(task.name) · \(errorMessage ?? "删除失败")") }
        }
    }

    func cancel(_ id: UUID) {
        needsFollowup.remove(id)
        workers[id]?.cancel()
        cancellations[id]?.cancel()
    }

    func acceptTrust(_ request: PendingHostTrust) {
        guard lifecycle == .active, pendingTrust?.id == request.id, let id = trustTaskID,
              let task = tasks.first(where: { $0.id == id }) else { return }
        let approved = trustTarget
        do {
            try approved?.validate(task: task, server: manager?.servers.first { $0.id == task.serverID })
        } catch {
            dismissTrust()
            errorMessage = "同步目标已变更或不可用，请重新核实。"
            return
        }
        do {
            try transport("").trust(request)
            dismissTrust()
            retryAfter[id] = nil
            run(id, approved: approved)
            tick(task)
        } catch { errorMessage = error.localizedDescription }
    }

    func dismissTrust() {
        pendingTrust = nil
        trustTaskID = nil
        trustTarget = nil
    }

    private func tick() {
        for task in tasks { tick(task) }
    }

    private func tick(_ task: FileSyncTask) {
        guard lifecycle == .active, task.enabled, task.id != trustTaskID else { return }
        if task.mode == .realtime {
            if let last = lastWatchSignal[task.id], Date().timeIntervalSince(last) > 35 {
                stopWatching(task.id)
                retryCounts[task.id] = min(5, (retryCounts[task.id] ?? 0) + 1)
                watchFailures[task.id] = "监听心跳超时，正在重连。每分钟继续补查。"
            }
            if watchWorkers[task.id] == nil && (retryAfter[task.id].map { $0 <= Date() } ?? true) {
                startWatching(task)
            }
        }
        if task.nextScheduledSync.map({ $0 <= Date() }) ?? true { run(task.id, automatic: true) }
    }

    private func stopWatching(_ id: UUID) {
        watchTokens[id] = nil
        watchWorkers.removeValue(forKey: id)?.cancel()
        watchSessions.removeValue(forKey: id)?.stop()
        lastWatchSignal[id] = nil
        watchStatus[id] = nil
        watchFailures[id] = nil
    }

    private func recordTrust(_ error: Error, for id: UUID, approved: FileSyncTransferTarget?) {
        guard pendingTrust == nil else { return }
        switch error {
        case RemoteFileError.hostNotTrusted(let trust), RemoteFileError.hostKeyChanged(let trust):
            trustTarget = approved; trustTaskID = id; pendingTrust = trust
        default: break
        }
    }

    private func requestEventSync(_ id: UUID) {
        guard lifecycle != .terminating else { return }
        if lifecycle == .checkingTermination || running.contains(id) { needsFollowup.insert(id) }
        else { run(id, automatic: true) }
    }

    private func resumeFollowup(_ id: UUID) {
        guard lifecycle == .active, needsFollowup.remove(id) != nil,
              tasks.contains(where: { $0.id == id && $0.enabled && $0.mode == .realtime }) else { return }
        run(id, automatic: true)
    }

    private func startWatching(_ task: FileSyncTask) {
        guard let manager else { return }
        let approved = task.approvedTarget
        let id = task.id
        let token = UUID()
        let session = FileSyncWatchSession()
        watchTokens[id] = token; watchSessions[id] = session
        lastWatchSignal[id] = Date()
        watchStatus[id] = "正在连接实时监听…"
        watchWorkers[id] = Task { [weak self] in
            guard let self else { return }
            // Separate control sockets prevent sync cleanup from closing the event channel.
            let service = transport("w" + String(token.uuidString.prefix(7)))
            defer {
                session.stop(); service.disconnect()
                if watchTokens[id] == token {
                    watchWorkers[id] = nil; watchSessions[id] = nil; lastWatchSignal[id] = nil
                }
            }
            do {
                try Task.checkCancellation()
                if let error = task.validationError { throw RemoteFileError.processFailed(error) }
                guard let server = manager.servers.first(where: { $0.id == task.serverID }) else {
                    throw RemoteFileError.processFailed("服务器已被删除。")
                }
                guard server.jumpHostID == nil else { throw RemoteFileError.processFailed("实时同步暂不支持跳板机。") }
                try approved?.validate(task: task, server: server)
                _ = try await service.connect(server: server, credential: manager.credential(for: server))
                try Task.checkCancellation()
                try approved?.validate(task: task, server: manager.servers.first { $0.id == task.serverID })
                var receivedReady = false
                for try await event in try service.watch(task, session: session) {
                    guard watchTokens[id] == token else { return }
                    try Task.checkCancellation()
                    lastWatchSignal[id] = Date()
                    guard receivedReady || event.type == "ready" else {
                        throw RemoteFileError.processFailed("监听程序未完成初始化，请检查版本和目录权限。")
                    }
                    switch event.type {
                    case "ready":
                        receivedReady = true
                        retryCounts[id] = 0
                        retryAfter[id] = nil
                        watchFailures[id] = nil
                        watchStatus[id] = "实时监听中 · 变更后约 1 秒触发"
                        requestEventSync(id)
                    case "change", "rescan": requestEventSync(id)
                    default: break
                    }
                }
                throw RemoteFileError.processFailed("实时监听连接已断开。")
            } catch {
                guard !Task.isCancelled, watchTokens[id] == token else { return }
                recordTrust(error, for: id, approved: approved)
                let attempts = min(5, (retryCounts[id] ?? 0) + 1)
                retryCounts[id] = attempts
                let delay = min(30, 1 << attempts)
                retryAfter[id] = Date().addingTimeInterval(TimeInterval(delay))
                watchStatus[id] = "监听不可用：\(error.localizedDescription) · \(delay) 秒后重连，可切换定时同步。"
                watchFailures[id] = watchStatus[id]
            }
        }
    }

    func isCurrent(_ request: FileSyncPreviewRequest) -> Bool {
        guard lifecycle != .terminating, let manager, !loadFailed, !running.contains(request.task.id), !isAwaitingTrust(request.task.id) else { return false }
        return request.matches(tasks.first { $0.id == request.task.id }, servers: manager.servers)
    }

    /// A task can change and change back before SwiftUI renders the next frame.
    /// Inspect the incoming @Published values synchronously and retire this
    /// snapshot at the first mismatch, even if the route is later restored.
    func observePreview(_ request: FileSyncPreviewRequest, for manager: ServerManager,
                        onInvalidation: @escaping @MainActor () -> Void) -> AnyCancellable {
        let id = request.task.id
        return Publishers.CombineLatest4($tasks, $running, manager.$servers, $lifecycle)
            .combineLatest($pendingTrust)
            .first { [weak self, weak manager] state, trust in
                let (tasks, running, servers, lifecycle) = state
                guard let self, let manager, self.manager === manager, !self.loadFailed, lifecycle == .active,
                      !running.contains(id), trust == nil || !self.isAwaitingTrust(id) else { return true }
                return !request.matches(tasks.first { $0.id == id }, servers: servers)
            }
            .sink { _ in onInvalidation() }
    }

    /// This path has its own connection and never records an attempt, publishes a
    /// notification, updates the schedule or resumes a transfer after host review.
    func preview(_ request: FileSyncPreviewRequest, accepting trust: PendingHostTrust? = nil) async throws -> FileSyncPreview {
        try Task.checkCancellation()
        guard let manager, isCurrent(request) else { throw FileSyncTransferTarget.changed }
        let service = transport("p" + String(UUID().uuidString.prefix(7)))
        defer { service.disconnect() }
        if let trust { try service.trust(trust) }
        return try await withTransferSource(request.task, manager: manager, service: service,
                                            approved: request.task.approvedTarget) { source, destination in
            guard isCurrent(request) else { throw FileSyncTransferTarget.changed }
            let result = try await service.previewChanges(source, to: destination)
            try Task.checkCancellation()
            guard isCurrent(request) else { throw FileSyncTransferTarget.changed }
            return result
        }
    }

    /// Keep host, bookmark, directory overlap and approval checks identical for
    /// previews and transfers, with the scoped resource open for the entire operation.
    private func withTransferSource<Result>(_ task: FileSyncTask, manager: ServerManager,
                                             service: any FileSyncTransport, approved: FileSyncTransferTarget?,
                                             action: (FileSyncTask, URL) async throws -> Result) async throws -> Result {
        try Task.checkCancellation()
        if let error = task.validationError { throw RemoteFileError.processFailed(error) }
        guard let server = manager.servers.first(where: { $0.id == task.serverID }) else {
            throw RemoteFileError.processFailed("服务器已被删除，请重新选择服务器。")
        }
        guard server.jumpHostID == nil else {
            throw RemoteFileError.processFailed("文件同步暂不支持跳板机，请使用可直接连接的服务器。")
        }
        guard let bookmark = task.localBookmark else { throw FileSyncTransferTarget.changed }
        let destination = try SecurityScopedBookmarkService.resolve(bookmark)
        let access = destination.startAccessingSecurityScopedResource()
        defer { if access { destination.stopAccessingSecurityScopedResource() } }
        guard destination.resolvingSymlinksInPath().path != "/" else { throw RemoteFileError.processFailed("不能同步到磁盘根目录。") }
        guard !overlapsHistory(destination.path, task: task) else { throw RemoteFileError.processFailed("不能将历史存储目录用作同步目录。") }
        try approved?.validate(task: task, server: server, destination: destination)
        // Also pin ordinary scheduled pulls during login. A folder can be moved or
        // replaced while connecting, even when its bookmark originally resolved.
        let pinnedDirectory = approved == nil
            ? try FileSyncTransferTarget.directoryIdentity(path: task.localPath, destination: destination) : nil
        for other in tasks where other.id != task.id {
            let otherURL = try other.localBookmark.map(SecurityScopedBookmarkService.resolve) ?? URL(fileURLWithPath: other.localPath)
            guard !overlapsHistory(otherURL.path, task: task) else { throw RemoteFileError.processFailed("其他任务与历史版本目录重叠，请重新选择。") }
            if Self.overlaps(destination.path, otherURL.path) { throw RemoteFileError.processFailed("本地目录与另一个任务重叠，请重新选择。") }
        }
        _ = try await service.connect(server: server, credential: manager.credential(for: server))
        try Task.checkCancellation()
        try approved?.validate(task: task, server: manager.servers.first { $0.id == task.serverID }, destination: destination)
        if let pinnedDirectory {
            guard server.savedConnection(in: manager.servers)?.credentialID == server.credentialID,
                  try pinnedDirectory == FileSyncTransferTarget.directoryIdentity(path: task.localPath, destination: destination)
            else { throw FileSyncTransferTarget.changed }
        }
        return try await action(task.source(for: server), destination)
    }

    @discardableResult func run(_ id: UUID, approved: FileSyncTransferTarget? = nil, automatic: Bool = false) -> Task<Void, Error>? {
        // Watcher events and queued follow-ups cannot resubmit a pending host review.
        guard lifecycle == .active, id != trustTaskID, !running.contains(id), let task = tasks.first(where: { $0.id == id }),
              let manager else { return nil }
        let approved = approved ?? task.approvedTarget
        let attempt = UUID()
        transferIDs[id] = attempt
        running.insert(id)
        let cancellation = CancellableProcess()
        let started = ContinuousClock.now
        cancellations[id] = cancellation
        update(id) { $0.lastAttempt = Date(); $0.log = "正在连接服务器…" }
        workers[id] = Task { [weak self] in
            guard let self else { return }
            // Never reuse an earlier connection while its asynchronous disconnect is pending.
            let service = transport(String(attempt.uuidString.prefix(8)))
            defer {
                service.disconnect()
                running.remove(id); workers[id] = nil; cancellations[id] = nil; transferIDs[id] = nil
                resumeFollowup(id)
            }
            do {
                let output = try await withTransferSource(task, manager: manager, service: service, approved: approved) { source, destination in
                    try await self.pull(task, source: source, destination: destination, service: service, cancellation: cancellation)
                }
                let summary = await FileSyncPreview.summary(output)
                try Task.checkCancellation()
                let elapsed = started.duration(to: .now).components
                update(id) {
                    $0.lastSuccess = Date(); $0.log = "同步完成\n" + summary.log
                    $0.lastDuration = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                    $0.lastChangeCount = summary.count
                }
                let sink = alerts ?? .shared
                if sink.isEnabled(.fileSync), !automatic || task.lastFailure != nil || summary.count > 0 {
                    notifySyncEnded(id, succeeded: true, recovered: automatic && task.lastFailure != nil, sink: sink)
                }
            } catch {
                if Task.isCancelled { update(id) { $0.log = "同步已取消，下次将继续增量同步。" }; throw CancellationError() }
                recordTrust(error, for: id, approved: approved)
                update(id) { $0.log = "同步失败：\(error.localizedDescription)" }
                if !automatic || task.lastFailure != error.localizedDescription || isAwaitingTrust(id) {
                    notifySyncEnded(id, succeeded: false, sink: alerts ?? .shared)
                }
                throw error
            }
        }
        return workers[id]
    }

    private func pull(_ task: FileSyncTask, source: FileSyncTask, destination: URL, service: any FileSyncTransport,
                      cancellation: CancellableProcess) async throws -> String {
        let id = task.id
        guard let policy = task.historyPolicy else {
            update(id) { $0.log = "正在同步文件…" }
            return try await service.synchronize(source, to: destination, cancellation: cancellation)
        }
        update(id) { $0.log = "正在保护同步前的本地文件…" }
        guard let server = manager?.servers.first(where: { $0.id == task.serverID }) else { throw FileSyncTransferTarget.changed }
        let identity = try FileSyncTransferTarget.directoryIdentity(path: task.localPath, destination: destination)
        let version: FileSyncVersion?
        do { version = try await history.begin(taskID: id, name: task.name, destination: destination) }
        catch { throw RemoteFileError.processFailed("无法保存本地历史版本，已停止本次同步。\(error.localizedDescription)") }
        let output: String
        do {
            try Task.checkCancellation()
            guard server.savedConnection(in: manager?.servers ?? [])?.credentialID == server.credentialID,
                  try identity == FileSyncTransferTarget.directoryIdentity(path: task.localPath, destination: destination) else {
                throw FileSyncTransferTarget.changed
            }
            update(id) { $0.log = "正在同步文件…" }
            output = try await service.synchronize(source, to: destination, cancellation: cancellation)
            try Task.checkCancellation()
        } catch {
            do { _ = try await history.finish(version, taskID: id, success: false, policy: policy) }
            catch { errorMessage = "未能整理中断的同步，已保留同步前的版本。\(error.localizedDescription)" }
            throw error
        }
        do {
            if let warning = try await history.finish(version, taskID: id, success: true, policy: policy) { errorMessage = warning }
        } catch { errorMessage = "文件同步完成，但历史版本整理失败。\(error.localizedDescription)" }
        return output
    }

    private func update(_ id: UUID, change: (inout FileSyncTask) -> Void) {
        var updated = tasks
        guard let index = updated.firstIndex(where: { $0.id == id }) else { return }
        change(&updated[index]); _ = persist(updated)
    }

    @discardableResult private func persist(_ updated: [FileSyncTask]) -> Bool {
        guard !loadFailed else { errorMessage = Self.unreadableTasks; return false }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try PrivateFile.writeAtomically(JSONEncoder().encode(updated), to: fileURL)
            tasks = updated; return true
        } catch { errorMessage = "无法保存同步任务：\(error.localizedDescription)"; return false }
    }
}
