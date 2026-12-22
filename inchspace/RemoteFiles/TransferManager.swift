import Combine
import Foundation

@MainActor
final class TransferManager: ObservableObject {
    @Published private(set) var transfers: [FileTransfer] = []
    @Published private(set) var recoveryWarning: String?
    var onTransferEnded: ((FileTransfer) -> Void)?
    private let maximumConcurrentTransfers = 3
    private let store: TransferRecoveryStore?
    private var records: [UUID: TransferRecord] = [:]
    private var persisted = Set<UUID>()

    private struct Job {
        let initialTotalBytes: Int64
        let resumePlan: SFTPResumePlan?
        let route: TransferRoute?
        let estimateTotalBytes: (@MainActor () async -> Int64)?
        let progressSize: @MainActor () async -> Int64
        let operation: @MainActor (CancellableProcess) async throws -> Void
    }

    private struct Running {
        let transfer: FileTransfer
        let task: Task<Void, Never>
        var started = false
    }

    private var jobs: [UUID: Job] = [:]
    private var running: [UUID: Running] = [:]
    @Published private var cleanups: [UUID: (generation: UUID?, task: Task<Void, Never>)] = [:]

    init(recoveryDirectory: URL? = nil) {
        store = recoveryDirectory.map(TransferRecoveryStore.init)
        guard let store else { return }
        do {
            let (saved, invalid) = try store.load()
            records = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
            persisted = Set(records.keys)
            transfers = saved.map { $0.restoredRow() }
            if invalid > 0 { recoveryWarning = "已跳过 \(invalid) 条无法识别的传输记录。请检查 \(store.directory.path)。" }
        } catch { recoveryWarning = "无法读取传输记录。\(error.localizedDescription)" }
    }

    var isDraining: Bool { !running.isEmpty || !cleanups.isEmpty }
    private(set) var isTerminating = false

    func beginTermination() { isTerminating = true }

    func record(for id: UUID) -> TransferRecord? { records[id] }

    // Wait only for the writer of this particular staging file. An outstanding request
    // on the old connection must not delay unrelated jobs after a reconnect.
    func restoreTransfers(for route: TransferRoute, bind: @escaping @MainActor (TransferRecord) -> Void) {
        for row in transfers.reversed() where row.awaitingConnection {
            guard let record = records[row.id], record.route.target.id == route.target.id else { continue }
            guard record.route == route else {
                update(row.id) { $0.warning = "服务器、跳板机或主机密钥已变更。请连接原服务器或取消此任务。" }
                continue
            }
            if let writer = running[row.id]?.task {
                Task { @MainActor [weak self] in
                    await writer.value
                    guard let self, let current = self.records[row.id], current.route == route,
                          self.transfers.contains(where: { $0.attemptID == row.attemptID && $0.awaitingConnection }) else { return }
                    bind(current)
                }
            } else {
                bind(record)
            }
        }
    }

    @discardableResult
    func enqueue(
        direction: TransferDirection,
        source: String,
        destination: String,
        totalBytes: Int64,
        connectionGeneration: UUID? = nil,
        serverName: String? = nil,
        isDirectory: Bool = false,
        resumePlan: SFTPResumePlan? = nil,
        route: TransferRoute? = nil,
        restoring restoredID: UUID? = nil,
        estimateTotalBytes: (@MainActor () async -> Int64)? = nil,
        progressSize: @escaping @MainActor () async -> Int64,
        operation: @escaping @MainActor (CancellableProcess) async throws -> Void
    ) -> UUID {
        let id = restoredID ?? UUID()
        guard !isTerminating else { return id }
        if let restoredID {
            guard let record = records[restoredID], record.route == route, record.plan == resumePlan?.snapshot,
                  let index = transfers.firstIndex(where: { $0.id == id && $0.awaitingConnection }) else { return id }
            var row = record.restoredRow()
            row.awaitingConnection = false
            // The directory's own modification date does not reflect edits inside its children.
            row.requiresDirectoryConfirmation = record.plan.existing?.kind == .directory
            row.state = record.phase == .automatic && !row.requiresDirectoryConfirmation ? .waiting : .paused
            row.connectionGeneration = connectionGeneration
            row.serverName = serverName
            transfers[index] = row
        } else {
            let transfer = FileTransfer(id: id, direction: direction, source: source, destination: destination,
                                        filename: URL(fileURLWithPath: source).lastPathComponent, totalBytes: max(0, totalBytes),
                                        transferredBytes: 0, bytesPerSecond: 0, state: .waiting, connectionGeneration: connectionGeneration,
                                        serverName: serverName, isDirectory: isDirectory, isResumable: resumePlan != nil)
            transfers.insert(transfer, at: 0)
        }
        jobs[id] = Job(initialTotalBytes: max(0, totalBytes), resumePlan: resumePlan, route: route, estimateTotalBytes: estimateTotalBytes,
                       progressSize: progressSize, operation: operation)
        if let plan = resumePlan, route != nil {
            if restoredID == nil { register(id) }
            plan.onCheckpoint = { [weak self, weak plan] offset in
                guard let self, let plan, let record = self.records[id], record.phase != .publishing, self.cleanups[id] == nil else { return }
                // A saved progress sample can be stale, particularly if the stage disappeared.
                if let offset {
                    self.update(id) { $0.transferredBytes = offset; $0.hasPartialData = offset > 0 }
                }
                self.save(id, plan: plan)
            }
        }
        schedule()
        return id
    }

    func cancel(_ id: UUID) {
        guard let row = transfers.first(where: { $0.id == id }), row.canCancel || (row.state == .failed && row.hasPartialData) else { return }
        let record = records[id]
        forget(id)
        update(id) {
            stop(&$0)
            $0.awaitingConnection = false
            $0.requiresDirectoryConfirmation = false
        }
        if row.awaitingConnection, let record {
            discardOffline(record)
        } else {
            discardPartial(row, plan: jobs[id]?.resumePlan)
            if row.requiresDirectoryConfirmation { jobs[id] = nil }
        }
        schedule()
    }

    func pause(_ id: UUID) {
        guard let row = transfers.first(where: { $0.id == id }), row.canPause else { return }
        update(id) { stop(&$0, pausing: true) }
        save(id, phase: .paused)
        schedule()
    }

    func resume(_ id: UUID, confirmingDirectoryFor attempt: UUID? = nil) {
        guard let row = transfers.first(where: { $0.id == id }), row.canResume, jobs[id] != nil,
              !row.requiresDirectoryConfirmation || row.attemptID == attempt else { return }
        update(id) { $0.attemptID = UUID(); $0.state = .waiting; $0.requiresDirectoryConfirmation = false }
        save(id, phase: .automatic)
        schedule()
    }

    @discardableResult
    func invalidate(connectionGeneration: UUID, preservingTransfers: Bool = false) -> [Task<Void, Never>] {
        // Detach from the old login as a batch. Only a live service may finish an in-flight rename.
        var rows = transfers
        var changed = false
        for index in rows.indices where rows[index].connectionGeneration == connectionGeneration {
            let id = rows[index].id
            guard !rows[index].isPublishing, let job = jobs.removeValue(forKey: id) else { continue }
            changed = true
            if preservingTransfers, let plan = job.resumePlan, records[id] != nil {
                plan.isDisconnecting = true
                stop(&rows[index], pausing: true)
                save(id, plan: plan)
                if let record = records[id] { rows[index] = record.restoredRow() }
                continue
            }
            forget(id)
            if rows[index].canCancel { stop(&rows[index]) }
            rows[index].hasPartialData = false
            discardPartial(rows[index], plan: job.resumePlan)
        }
        if changed {
            transfers = rows
            schedule()
        }
        let active = running.values.filter { $0.transfer.connectionGeneration == connectionGeneration && cleanups[$0.transfer.id] == nil }
        return active.map(\.task) + cleanups.values.filter { $0.generation == connectionGeneration }.map(\.task)
    }

    private func stop(_ transfer: inout FileTransfer, pausing: Bool = false) {
        transfer.state = pausing ? .paused : .cancelled
        transfer.bytesPerSecond = 0
        if !pausing { transfer.hasPartialData = false; transfer.error = nil }
        guard let active = running[transfer.id] else { return }
        active.task.cancel()
        // Once started, the process may still be writing or cleaning up its staging path.
        if !active.started { running[transfer.id] = nil }
    }

    private func discardPartial(_ row: FileTransfer, plan: SFTPResumePlan?) {
        guard let plan, cleanups[row.id] == nil, plan.hasStaging || running[row.id] != nil else { return }
        let active = running[row.id]?.task
        // A cancelled child process may still be writing. Keep this plan out of retries until cleanup finishes.
        let cleanup = Task { @MainActor in
            await active?.value
            if let warning = await plan.discard() { self.update(row.id) { $0.warning = warning } }
            self.cleanups[row.id] = nil
            self.schedule()
        }
        cleanups[row.id] = (row.connectionGeneration, cleanup)
    }

    private func discardOffline(_ record: TransferRecord) {
        guard let path = record.plan.stagingPath else { return }
        if record.plan.direction == .upload {
            update(record.id) { $0.warning = "服务器未连接，请在原服务器上检查并清理暂存文件 \(path)。" }
            return
        }
        let active = running[record.id]?.task
        let cleanup = Task { @MainActor in
            await active?.value
            if let warning = await record.plan.discardLocal() { self.update(record.id) { $0.warning = warning } }
            self.cleanups[record.id] = nil
        }
        cleanups[record.id] = (nil, cleanup)
    }

    func canRetry(_ id: UUID) -> Bool {
        // A fresh retry must never inherit a staging file that is still being removed.
        guard jobs[id] != nil, cleanups[id] == nil, let row = transfers.first(where: { $0.id == id }) else { return false }
        return row.state == .failed || row.state == .cancelled
    }

    func retry(_ id: UUID) {
        guard canRetry(id), let job = jobs[id] else { return }
        update(id) {
            $0.attemptID = UUID()
            $0.state = .waiting
            $0.error = nil
            $0.warning = nil
            $0.totalBytes = job.initialTotalBytes
            $0.transferredBytes = $0.hasPartialData ? job.resumePlan?.partialBytes ?? 0 : 0
            $0.bytesPerSecond = 0
        }
        if records[id] != nil { save(id, phase: .automatic) }
        else { register(id) }
        schedule()
    }

    var hasClearableTransfers: Bool { transfers.contains(where: canClear) }

    private func canClear(_ transfer: FileTransfer) -> Bool {
        transfer.state == .completed || transfer.state == .cancelled || (transfer.state == .failed && (transfer.isResumable || jobs[transfer.id] == nil))
    }

    func clearCompleted() {
        for transfer in transfers where canClear(transfer) {
            forget(transfer.id)
            discardPartial(transfer, plan: jobs.removeValue(forKey: transfer.id)?.resumePlan)
        }
        transfers.removeAll(where: canClear)
    }

    private func canStart(_ transfer: FileTransfer) -> Bool {
        guard transfer.state == .waiting, running[transfer.id] == nil, cleanups[transfer.id] == nil else { return false }
        guard let generation = transfer.connectionGeneration else { return true }
        // A download destination is shared by all servers. An upload path belongs to its connection.
        return !running.values.contains { active in
            let other = active.transfer
            return other.connectionGeneration != nil && other.direction == transfer.direction
                && other.destination == transfer.destination
                && (transfer.direction == .download || other.connectionGeneration == generation)
        }
    }

    private func schedule() {
        guard !isTerminating else { return }
        // Rows display newest first. Start the oldest eligible transfer, skipping occupied destinations.
        // Detached connections can take time to drain. Their cancelled jobs retain the
        // destination lock, but cannot exhaust all slots for a newly connected server.
        while running.values.count(where: { !$0.task.isCancelled }) < maximumConcurrentTransfers,
              let transfer = transfers.last(where: canStart),
              let job = jobs[transfer.id] {
            let task = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.running[transfer.id]?.started = true
                await self.run(transfer, job: job)
                self.running[transfer.id] = nil
                self.schedule()
            }
            running[transfer.id] = Running(transfer: transfer, task: task)
            update(transfer.id) { $0.state = .transferring }
        }
    }

    private func run(_ transfer: FileTransfer, job: Job) async {
        let token = CancellableProcess()
        let monitor = Task {
            // SFTP has no recursive stat. Polling a folder would open one session per child directory on every tick.
            guard transfer.direction != .upload || !transfer.isDirectory else { return }
            await self.monitor(transfer, size: job.progressSize)
        }
        let estimate = job.estimateTotalBytes.map { measure in
            Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }
                let bytes = await measure()
                guard !Task.isCancelled, let self, self.isCurrent(transfer), bytes > 0 else { return }
                self.update(transfer.id) {
                    $0.totalBytes = bytes
                    $0.transferredBytes = min(bytes, $0.transferredBytes)
                }
            }
        }
        token.onPublishing = { [weak self] in
            guard let self, self.isCurrent(transfer) else { throw CancellationError() }
            // Never replay a rename after an unexpected quit. A download swap can leave the
            // original destination inside the staging directory until cleanup completes.
            guard self.save(transfer.id, plan: job.resumePlan, phase: .publishing) else {
                throw RemoteFileError.processFailed("无法更新断点记录，已暂缓替换目标文件。请检查本机磁盘空间和写入权限。")
            }
            monitor.cancel()
            estimate?.cancel()
            self.update(transfer.id) { $0.isPublishing = true; $0.bytesPerSecond = 0 }
        }
        defer { token.onPublishing = nil; monitor.cancel(); estimate?.cancel() }

        let state: TransferState
        var message: String?
        var needsNewSelection = false
        do {
            try await withTaskCancellationHandler {
                try await job.operation(token)
            } onCancel: {
                token.cancel()
                monitor.cancel()
                estimate?.cancel()
            }
            state = .completed
        } catch is CancellationError {
            // A failed authorization check before publication can also throw CancellationError.
            // An explicit cancel has already stopped the row and cancelled its task.
            if !Task.isCancelled, job.resumePlan != nil, isCurrent(transfer) {
                state = .failed
                message = "未能确认当前连接，已保留任务。请核对服务器配置后重试。"
            } else { state = .cancelled }
        } catch RemoteFileError.destinationChanged {
            // Replaying the operation would use an obsolete replacement approval.
            state = .failed
            needsNewSelection = true
            message = RemoteFileError.destinationChanged.localizedDescription
        } catch SFTPResumeError.sourceChanged {
            state = .failed
            needsNewSelection = true
            message = SFTPResumeError.sourceChanged.localizedDescription
        } catch {
            state = .failed
            message = error.localizedDescription
        }
        if let plan = job.resumePlan, jobs[transfer.id] != nil || records[transfer.id] != nil, cleanups[transfer.id] == nil {
            // The last progress poll can predate the actual pause by up to a full tick.
            update(transfer.id) {
                guard $0.state == .paused || $0.state == .waiting || state == .failed else { return }
                if !plan.hasCheckpoint { $0.transferredBytes = 0 }
                else { $0.transferredBytes = max($0.transferredBytes, plan.partialBytes) }
                $0.hasPartialData = plan.hasCheckpoint
            }
            if !isCurrent(transfer) { save(transfer.id, plan: plan) }
        }
        guard !Task.isCancelled, isCurrent(transfer) else { return }
        let publishing = transfers.contains { $0.id == transfer.id && $0.isPublishing }
        if publishing && state != .completed {
            needsNewSelection = true
            if let record = records[transfer.id] { message = [message, record.uncertainResult].compactMap { $0 }.joined(separator: " ") }
        }
        if state == .cancelled && !publishing { discardPartial(transfer, plan: job.resumePlan) }
        if state == .completed || needsNewSelection { jobs[transfer.id] = nil }
        update(transfer.id) {
            $0.state = state
            $0.isPublishing = false
            $0.error = message
            $0.warning = token.publishWarning
            $0.bytesPerSecond = 0
            if state == .cancelled || needsNewSelection { $0.hasPartialData = false }
            if state == .completed {
                $0.hasPartialData = false
                if $0.totalBytes > 0 { $0.transferredBytes = $0.totalBytes }
            }
        }
        if state == .failed && !needsNewSelection { save(transfer.id, plan: job.resumePlan, phase: .paused) }
        else if !publishing || state == .completed { forget(transfer.id) }
        if state != .cancelled, let row = transfers.first(where: { $0.id == transfer.id }) {
            onTransferEnded?(row)
        }
    }

    private func monitor(_ transfer: FileTransfer, size: @MainActor () async -> Int64) async {
        var samples: [(TimeInterval, Int64)] = []
        var lastSave = ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled, isCurrent(transfer) {
            // A transient size lookup failure reports zero. Keep the last good sample for this attempt.
            let sample = await size()
            guard !Task.isCancelled, isCurrent(transfer), let current = transfers.first(where: { $0.id == transfer.id }) else { return }
            let bytes = max(current.transferredBytes, sample)
            if let previous = samples.last, previous.1 > bytes { samples.removeAll() }
            let now = ProcessInfo.processInfo.systemUptime
            samples.append((now, bytes))
            samples.removeAll { now - $0.0 > 4 }
            let speed: Double
            if let first = samples.first, now - first.0 > 0.5 {
                speed = Double(bytes - first.1) / (now - first.0)
            } else { speed = 0 }
            update(transfer.id) {
                $0.transferredBytes = $0.totalBytes > 0 ? min(bytes, $0.totalBytes) : bytes
                $0.bytesPerSecond = speed
            }
            if now - lastSave >= 5, let record = records[transfer.id], bytes != record.displayedBytes {
                lastSave = now
                save(transfer.id)
            }
            try? await Task.sleep(for: .milliseconds(750))
        }
    }

    private func isCurrent(_ transfer: FileTransfer) -> Bool {
        transfers.contains { $0.id == transfer.id && $0.attemptID == transfer.attemptID && $0.state == .transferring }
    }

    private func update(_ id: UUID, _ body: (inout FileTransfer) -> Void) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        body(&transfers[index])
    }

    private func register(_ id: UUID) {
        guard let job = jobs[id], let plan = job.resumePlan, let route = job.route,
              let row = transfers.first(where: { $0.id == id }), let serverName = row.serverName else { return }
        guard (try? plan.snapshot.validate()) != nil else {
            update(id) { $0.warning = "无法记录此文件的断点，断开后需重新传输。" }
            return
        }
        records[id] = TransferRecord(id: id, route: route, serverName: serverName, plan: plan.snapshot)
        save(id, phase: row.state == .paused ? .paused : .automatic)
    }

    // False means a stale, replayable file may still exist on disk. In particular the
    // caller may not proceed to a rename until that file has been superseded or removed.
    @discardableResult
    private func save(_ id: UUID, plan: SFTPResumePlan? = nil, phase: TransferRecord.Phase? = nil) -> Bool {
        guard var record = records[id] else { return true }
        if let phase { record.phase = phase }
        if let plan { record.plan = plan.snapshot }
        let displayed = transfers.first { $0.id == id }?.transferredBytes ?? 0
        record.displayedBytes = record.plan.stagingPath == nil ? 0 : max(displayed, record.plan.partialBytes)
        // Paused and queued files usually need no further writes on disconnect or quit.
        if persisted.contains(id), records[id] == record { return true }
        records[id] = record
        guard let store else { return true }
        do {
            try store.save(record)
            persisted.insert(id)
        } catch {
            persisted.remove(id)
            recoveryWarning = "无法保存断点，退出后可能无法恢复。\(error.localizedDescription)"
            do { try store.remove(id) } catch {
                recoveryWarning = "无法保存或清除旧断点，重启后请核对传输状态。\(error.localizedDescription)"
                return false
            }
        }
        return true
    }

    private func forget(_ id: UUID) {
        guard records.removeValue(forKey: id) != nil else { return }
        persisted.remove(id)
        do { try store?.remove(id) }
        catch { recoveryWarning = "无法清除断点，重新启动后可能仍会看到此任务。\(error.localizedDescription)" }
    }
}
