import Combine
import Foundation

@MainActor
protocol FileSyncTransport: AnyObject {
    func connect(server: Server, credential: SSHCredential?) async throws -> String
    func trust(_ request: PendingHostTrust) throws
    func synchronize(_ task: FileSyncTask, to destination: URL, cancellation: CancellableProcess) async throws -> String
    func watch(_ task: FileSyncTask, session: FileSyncWatchSession) throws -> AsyncThrowingStream<FileSyncWatchEvent, Error>
    func disconnect()
}

extension RemoteFileService: FileSyncTransport {}

@MainActor
final class FileSyncStore: ObservableObject {
    @Published private(set) var tasks: [FileSyncTask] = []
    @Published private(set) var running: Set<UUID> = []
    @Published private(set) var watchStatus: [UUID: String] = [:]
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
    private let alerts: PetAlertSink?
    private let transport: @MainActor (String) -> any FileSyncTransport

    init(fileURL: URL? = nil, alerts: PetAlertSink? = nil,
         transport: @escaping @MainActor (String) -> any FileSyncTransport = { RemoteFileService(controlSuffix: $0) }) {
        self.alerts = alerts
        self.transport = transport
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("vip.lylab.inchspace/file-sync.json")
        do {
            if FileManager.default.fileExists(atPath: self.fileURL.path) {
                tasks = try JSONDecoder().decode([FileSyncTask].self, from: Data(contentsOf: self.fileURL))
            }
        } catch { errorMessage = "无法读取同步任务：\(error.localizedDescription)" }
    }

    func start(manager: ServerManager) {
        guard timer == nil else { return }
        self.manager = manager
        timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.tick() }
        tick()
    }

    func isReady(for manager: ServerManager) -> Bool { self.manager === manager }

    func isAwaitingTrust(_ id: UUID) -> Bool { trustTaskID == id }

    func save(_ task: FileSyncTask, approved: FileSyncTransferTarget? = nil) -> Bool {
        if let error = task.validationError { errorMessage = error; return false }
        if tasks.contains(where: { $0.id != task.id && Self.overlaps($0.localPath, task.localPath) }) {
            errorMessage = "保存目录不能与其他同步任务相同或互相嵌套。"; return false
        }
        // A manual edit explicitly selects the new configuration. Only an approved
        // automatic resume must keep checking the same target after an app restart.
        var task = task
        task.approvedTarget = approved
        var updated = tasks
        if let index = updated.firstIndex(where: { $0.id == task.id }) { updated[index] = task }
        else { updated.append(task) }
        guard persist(updated) else { return false }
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
        guard pendingTrust?.id == request.id, let id = trustTaskID,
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
        guard task.enabled && task.id != trustTaskID else { return }
        if task.mode == .realtime {
            if let last = lastWatchSignal[task.id], Date().timeIntervalSince(last) > 35 {
                stopWatching(task.id)
                watchStatus[task.id] = "监听心跳超时，正在重连；将补同步遗漏的变更。"
            }
            if watchWorkers[task.id] == nil && (retryAfter[task.id].map { $0 <= Date() } ?? true) {
                startWatching(task)
            }
        }
        let interval = task.mode == .realtime ? 60 : task.interval
        if task.lastAttempt.map({ Date().timeIntervalSince($0) >= interval }) ?? true { run(task.id, automatic: true) }
    }

    private func stopWatching(_ id: UUID) {
        watchTokens[id] = nil
        watchWorkers.removeValue(forKey: id)?.cancel()
        watchSessions.removeValue(forKey: id)?.stop()
        lastWatchSignal[id] = nil
        watchStatus[id] = nil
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
        if running.contains(id) { needsFollowup.insert(id) }
        else { run(id, automatic: true) }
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
                        watchStatus[id] = "实时监听中 · 变更后约 1 秒触发"
                        requestEventSync(id)
                    case "change", "rescan": requestEventSync(id)
                    default: break
                    }
                }
            } catch {
                guard !Task.isCancelled, watchTokens[id] == token else { return }
                recordTrust(error, for: id, approved: approved)
                let attempts = min(5, (retryCounts[id] ?? 0) + 1)
                retryCounts[id] = attempts
                let delay = min(30, 1 << attempts)
                retryAfter[id] = Date().addingTimeInterval(TimeInterval(delay))
                watchStatus[id] = "监听不可用：\(error.localizedDescription) · \(delay) 秒后重连，可切换定时同步。"
            }
        }
    }

    @discardableResult func run(_ id: UUID, approved: FileSyncTransferTarget? = nil, automatic: Bool = false) -> Task<Void, Error>? {
        // Watcher events and queued follow-ups cannot resubmit a pending host review.
        guard id != trustTaskID, !running.contains(id), let task = tasks.first(where: { $0.id == id }),
              let manager else { return nil }
        let approved = approved ?? task.approvedTarget
        let attempt = UUID()
        transferIDs[id] = attempt
        running.insert(id)
        let cancellation = CancellableProcess()
        cancellations[id] = cancellation
        update(id) { $0.lastAttempt = Date(); $0.log = "正在连接服务器…" }
        workers[id] = Task { [weak self] in
            guard let self else { return }
            // Never reuse an earlier connection while its asynchronous disconnect is pending.
            let service = transport(String(attempt.uuidString.prefix(8)))
            defer {
                service.disconnect()
                running.remove(id); workers[id] = nil; cancellations[id] = nil; transferIDs[id] = nil
                if needsFollowup.remove(id) != nil,
                   tasks.contains(where: { $0.id == id && $0.enabled && $0.mode == .realtime }) {
                    run(id, automatic: true)
                }
            }
            do {
                try Task.checkCancellation()
                if let error = task.validationError { throw RemoteFileError.processFailed(error) }
                guard let server = manager.servers.first(where: { $0.id == task.serverID }) else {
                    throw RemoteFileError.processFailed("服务器已被删除，请重新选择服务器。")
                }
                guard server.jumpHostID == nil else {
                    throw RemoteFileError.processFailed("文件同步暂不支持跳板机，请使用可直接连接的服务器。")
                }
                let destination = try SecurityScopedBookmarkService.resolve(task.localBookmark!)
                let access = destination.startAccessingSecurityScopedResource()
                defer { if access { destination.stopAccessingSecurityScopedResource() } }
                guard destination.resolvingSymlinksInPath().path != "/" else { throw RemoteFileError.processFailed("不能同步到磁盘根目录。") }
                try approved?.validate(task: task, server: server, destination: destination)
                for other in tasks where other.id != id {
                    let otherURL = try other.localBookmark.map(SecurityScopedBookmarkService.resolve) ?? URL(fileURLWithPath: other.localPath)
                    if Self.overlaps(destination.path, otherURL.path) { throw RemoteFileError.processFailed("本地目录与另一个任务重叠，请重新选择。") }
                }
                _ = try await service.connect(server: server, credential: manager.credential(for: server))
                try Task.checkCancellation()
                try approved?.validate(task: task, server: manager.servers.first { $0.id == task.serverID }, destination: destination)
                update(id) { $0.log = "正在同步文件…" }
                var source = task
                let host = server.host.contains(":") ? "[\(server.host)]" : server.host
                let path = task.remotePath.hasSuffix("/") ? task.remotePath : task.remotePath + "/"
                source.remotePath = "\(server.user)@\(host):\(FileSyncTask.shellQuote(path))"
                let output = try await service.synchronize(source, to: destination, cancellation: cancellation)
                try Task.checkCancellation()
                update(id) { $0.lastSuccess = Date(); $0.log = "同步完成\n" + output }
                let sink = alerts ?? .shared
                if sink.isEnabled(.fileSync), !automatic || task.lastFailure != nil || Self.hasSyncChanges(output) {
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

    private func update(_ id: UUID, change: (inout FileSyncTask) -> Void) {
        var updated = tasks
        guard let index = updated.firstIndex(where: { $0.id == id }) else { return }
        change(&updated[index]); _ = persist(updated)
    }

    @discardableResult private func persist(_ updated: [FileSyncTask]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: fileURL, options: .atomic)
            tasks = updated; return true
        } catch { errorMessage = "无法保存同步任务：\(error.localizedDescription)"; return false }
    }
}
