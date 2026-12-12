import Combine
import Foundation

@MainActor
final class FileSyncStore: ObservableObject {
    @Published private(set) var tasks: [FileSyncTask] = []
    @Published private(set) var running: Set<UUID> = []
    @Published private(set) var watchStatus: [UUID: String] = [:]
    @Published var errorMessage: String?
    @Published var showsEditor = false
    @Published var requestedServerID: UUID?
    var requestedRemotePath = ""
    @Published var pendingTrust: PendingHostTrust?
    private var trustTaskID: UUID?
    private var manager: ServerManager?
    private var timer: AnyCancellable?
    private var workers: [UUID: Task<Void, Error>] = [:]
    private var cancellations: [UUID: CancellableProcess] = [:]
    private var watchWorkers: [UUID: Task<Void, Never>] = [:]
    private var watchSessions: [UUID: FileSyncWatchSession] = [:]
    private var watchTokens: [UUID: UUID] = [:]
    private var lastWatchSignal: [UUID: Date] = [:]
    private var retryAfter: [UUID: Date] = [:]
    private var retryCounts: [UUID: Int] = [:]
    private var needsFollowup: Set<UUID> = []
    private let fileURL: URL

    init(fileURL: URL? = nil) {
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

    func save(_ task: FileSyncTask) -> Bool {
        if let error = task.validationError { errorMessage = error; return false }
        if tasks.contains(where: { $0.id != task.id && Self.overlaps($0.localPath, task.localPath) }) {
            errorMessage = "保存目录不能与其他同步任务相同或互相嵌套。"; return false
        }
        var updated = tasks
        if let index = updated.firstIndex(where: { $0.id == task.id }) { updated[index] = task }
        else { updated.append(task) }
        guard persist(updated) else { return false }
        // An editor may remain open while a remote event starts a transfer.
        // Stop that transfer before applying new directory or deletion settings.
        cancel(task.id)
        stopWatching(task.id)
        retryAfter[task.id] = nil; retryCounts[task.id] = nil
        if !task.enabled { cancel(task.id) }
        tick()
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

    func acceptTrust() {
        guard let pendingTrust, let id = trustTaskID else { return }
        do {
            try RemoteFileService().trust(pendingTrust)
            self.pendingTrust = nil; trustTaskID = nil
            retryAfter[id] = nil
            run(id)
            tick()
        } catch { errorMessage = error.localizedDescription }
    }

    func dismissTrust() {
        pendingTrust = nil
        trustTaskID = nil
    }

    private func tick() {
        for task in tasks where task.enabled && task.id != trustTaskID {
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
            if task.lastAttempt.map({ Date().timeIntervalSince($0) >= interval }) ?? true { run(task.id) }
        }
    }

    private func stopWatching(_ id: UUID) {
        watchTokens[id] = nil
        watchWorkers.removeValue(forKey: id)?.cancel()
        watchSessions.removeValue(forKey: id)?.stop()
        lastWatchSignal[id] = nil
        watchStatus[id] = nil
    }

    private func recordTrust(_ error: Error, for id: UUID) {
        guard pendingTrust == nil else { return }
        switch error {
        case RemoteFileError.hostNotTrusted(let trust), RemoteFileError.hostKeyChanged(let trust):
            pendingTrust = trust; trustTaskID = id
        default: break
        }
    }

    private func requestEventSync(_ id: UUID) {
        if running.contains(id) { needsFollowup.insert(id) }
        else { run(id) }
    }

    private func startWatching(_ task: FileSyncTask) {
        guard let manager else { return }
        let id = task.id
        let token = UUID()
        let session = FileSyncWatchSession()
        watchTokens[id] = token; watchSessions[id] = session
        lastWatchSignal[id] = Date()
        watchStatus[id] = "正在连接实时监听…"
        watchWorkers[id] = Task { [weak self] in
            guard let self else { return }
            // Separate control sockets prevent sync cleanup from closing the event channel.
            let service = RemoteFileService(controlSuffix: "w" + String(token.uuidString.prefix(7)))
            defer {
                session.stop(); service.disconnect()
                if watchTokens[id] == token {
                    watchWorkers[id] = nil; watchSessions[id] = nil; lastWatchSignal[id] = nil
                }
            }
            do {
                if let error = task.validationError { throw RemoteFileError.processFailed(error) }
                guard let server = manager.servers.first(where: { $0.id == task.serverID }) else {
                    throw RemoteFileError.processFailed("服务器已被删除。")
                }
                guard server.jumpHostID == nil else { throw RemoteFileError.processFailed("实时同步暂不支持跳板机。") }
                _ = try await service.connect(server: server, credential: manager.credential(for: server))
                try Task.checkCancellation()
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
                recordTrust(error, for: id)
                let attempts = min(5, (retryCounts[id] ?? 0) + 1)
                retryCounts[id] = attempts
                let delay = min(30, 1 << attempts)
                retryAfter[id] = Date().addingTimeInterval(TimeInterval(delay))
                watchStatus[id] = "监听不可用：\(error.localizedDescription) · \(delay) 秒后重连，可切换定时同步。"
            }
        }
    }

    @discardableResult func run(_ id: UUID) -> Task<Void, Error>? {
        guard !running.contains(id), let task = tasks.first(where: { $0.id == id }), let manager else { return nil }
        running.insert(id)
        let cancellation = CancellableProcess()
        cancellations[id] = cancellation
        update(id) { $0.lastAttempt = Date(); $0.log = "正在连接服务器…" }
        workers[id] = Task { [weak self] in
            guard let self else { return }
            let service = RemoteFileService(controlSuffix: String(id.uuidString.prefix(8)))
            defer {
                service.disconnect()
                running.remove(id); workers[id] = nil; cancellations[id] = nil
                if needsFollowup.remove(id) != nil,
                   tasks.contains(where: { $0.id == id && $0.enabled && $0.mode == .realtime }) {
                    run(id)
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
                for other in tasks where other.id != id {
                    let otherURL = try other.localBookmark.map(SecurityScopedBookmarkService.resolve) ?? URL(fileURLWithPath: other.localPath)
                    if Self.overlaps(destination.path, otherURL.path) { throw RemoteFileError.processFailed("本地目录与另一个任务重叠，请重新选择。") }
                }
                _ = try await service.connect(server: server, credential: manager.credential(for: server))
                try Task.checkCancellation()
                update(id) { $0.log = "正在同步文件…" }
                var source = task
                let host = server.host.contains(":") ? "[\(server.host)]" : server.host
                let path = task.remotePath.hasSuffix("/") ? task.remotePath : task.remotePath + "/"
                source.remotePath = "\(server.user)@\(host):\(FileSyncTask.shellQuote(path))"
                let output = try await service.synchronize(source, to: destination, cancellation: cancellation)
                try Task.checkCancellation()
                update(id) { $0.lastSuccess = Date(); $0.log = "同步完成\n" + output }
            } catch {
                if Task.isCancelled { update(id) { $0.log = "同步已取消，下次将继续增量同步。" }; throw CancellationError() }
                recordTrust(error, for: id)
                update(id) { $0.log = "同步失败：\(error.localizedDescription)" }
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
