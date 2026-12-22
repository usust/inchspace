import Foundation

extension AIChatResourceFields {
    static func syncFields(_ store: FileSyncStore, servers: ServerManager) -> [AIConfigField] {
        let plans = Records<FileSyncTask>(list: {
            guard !store.loadFailed else { throw AIChatToolError.unavailable }
            return store.tasks
        }, name: \.name, detail: { task in
            let protection = task.historyPolicy == nil ? "未开启版本保护" : "已开启版本保护"
            return "\(task.planLabel) · 服务器 → 本机 · \(protection)"
        }, revision: { task in
            var snapshot = task
            snapshot.log = ""
            snapshot.lastAttempt = nil
            snapshot.lastSuccess = nil
            snapshot.lastDuration = nil
            snapshot.lastChangeCount = nil
            let server = servers.servers.filter { $0.id == task.serverID }
            return try fingerprint(snapshot) + fingerprint(server)
        })
        func persist(_ original: FileSyncTask, change: (inout FileSyncTask) throws -> Void) async throws {
            var draft = original
            try change(&draft)
            guard draft.validationError == nil, !store.running.contains(draft.id), !store.isAwaitingTrust(draft.id) else {
                throw AIChatToolError.unavailable
            }
            // A confirmed resume binds the complete task, including its name.
            // Revalidate the old route before re-binding the new schedule to it.
            var approval: FileSyncTransferTarget?
            let planChanged = original.interval != draft.interval || original.historyPolicy != draft.historyPolicy
            if original.approvedTarget != nil || (original.enabled && planChanged) {
                let matches = servers.servers.filter { $0.id == original.serverID }
                guard !servers.loadFailed, matches.count == 1, let server = matches.first,
                      !original.deletesLocalFiles, server.jumpHostID == nil else { throw AIChatToolError.unavailable }
                do {
                    try original.approvedTarget?.validate(task: original, server: server)
                    let updated = try await FileSyncTransferTarget.prepare(server: server, task: draft)
                    try Task.checkCancellation()
                    guard servers.servers.filter({ $0.id == original.serverID }) == [server],
                          try plans.current(original.id) == original else { throw AIChatToolError.staleTarget }
                    try original.approvedTarget?.validate(task: original, server: server)
                    try updated.validate(task: draft, server: server)
                    if original.approvedTarget != nil { approval = updated }
                } catch is CancellationError { throw CancellationError() }
                catch { throw AIChatToolError.staleTarget }
            }
            try Task.checkCancellation()
            guard try plans.current(original.id) == original else { throw AIChatToolError.staleTarget }
            guard store.savePlanEdit(draft, replacing: original, approved: approval) else { throw AIChatToolError.executionFailed }
        }
        let scheduleRisk = "更改计划可能提前下一次从服务器到本机的自动同步，覆盖本机同名文件。"
        let modeRisk = "实时计划恢复后会在服务器启动监听并持续同步。修改模式保持暂停。"
        let historyRisk = "版本保护影响后续同步前的备份。降低上限可能在同步成功后清理旧版本，撤销配置无法恢复已清理的文件。"
        func historyLimit(_ key: String, _ title: String, _ choices: [Int], _ initial: Int,
                          read: @escaping (FileSyncHistoryPolicy) -> Int?,
                          write: @escaping (inout FileSyncHistoryPolicy, Int) -> Void) -> AIConfigField {
            let options = choices.map(String.init).joined(separator: "/")
            return plans.field(key, "同步版本保护已开启时\(title)（\(options)）", .int(choices.min()!...choices.max()!),
                               reset: .int(initial), risk: historyRisk, validate: { value in
                guard case .int(let number) = value, choices.contains(number) else { throw AIChatToolError.invalidCall }
            }, read: { task in
                guard let policy = task.historyPolicy, let number = read(policy), choices.contains(number) else {
                    throw AIChatToolError.unavailable
                }
                return .int(number)
            }) { task, value in
                guard var policy = task.historyPolicy, case .int(let number) = value else { throw AIChatToolError.unavailable }
                write(&policy, number)
                try await persist(task) { $0.historyPolicy = policy }
            }
        }
        return [
            plans.rename("sync.name", "文件同步任务名称") { task, name in
                try await persist(task) { $0.name = name }
            },
            plans.field("sync.intervalSeconds", "定时同步间隔秒数（60/300/900/1800/3600）", .int(60...3600),
                        reset: .int(300), risk: scheduleRisk,
                        validate: { value in
                guard case .int(let seconds) = value, syncIntervals.contains(seconds) else { throw AIChatToolError.invalidCall }
            }, riskForTarget: { $0.enabled ? scheduleRisk : nil }, read: { task in
                guard task.mode == .scheduled, let seconds = Int(exactly: task.interval), syncIntervals.contains(seconds)
                else { throw AIChatToolError.unavailable }
                return .int(seconds)
            }) { task, value in
                guard task.mode == .scheduled, case .int(let seconds) = value else { throw AIChatToolError.unavailable }
                try await persist(task) { $0.interval = TimeInterval(seconds) }
            },
            plans.field("sync.mode", "已暂停的同步模式（使用默认监听参数）", .choice(FileSyncMode.allCases.map(\.rawValue)),
                        reset: .string(FileSyncMode.scheduled.rawValue),
                        risk: modeRisk,
                        riskForTarget: { $0.enabled ? modeRisk : nil },
                        read: { .string($0.mode.rawValue) }) { task, value in
                guard !task.enabled, task.realtime == nil || task.realtime == FileSyncRealtimeConfiguration(),
                      case .string(let raw) = value, let mode = FileSyncMode(rawValue: raw) else { throw AIChatToolError.unavailable }
                try await persist(task) { $0.mode = mode }
            },
            plans.field("sync.debounceMilliseconds", "已暂停的实时同步变更合并毫秒数", .int(200...5000), reset: .int(800),
                        risk: scheduleRisk,
                        riskForTarget: { $0.enabled ? scheduleRisk : nil },
                        read: { task in
                guard let watcher = task.realtime else { throw AIChatToolError.unavailable }
                return .int(watcher.debounceMilliseconds)
            }) { task, value in
                guard !task.enabled, task.mode == .realtime, case .int(let ms) = value else { throw AIChatToolError.unavailable }
                try await persist(task) { $0.realtime?.debounceMilliseconds = ms }
            },
            // The complete policy is one reversible value, including the disabled
            // state. A boolean would discard custom limits when a user undoes it.
            plans.field("sync.historyPolicy", "同步版本保护，关闭用 off，开启用 天数,版本数,MB（默认 30,20,5000）",
                        .text(32), reset: .string("off"), risk: historyRisk, validate: { _ = try parseHistory($0) }, read: { task in
                guard let policy = task.historyPolicy else { return .string("off") }
                guard let mb = historyMegabytes(policy) else { throw AIChatToolError.unavailable }
                let value = AIConfigValue.string("\(policy.days),\(policy.versions),\(mb)")
                guard try parseHistory(value) == policy else { throw AIChatToolError.unavailable }
                return value
            }) { task, value in
                let policy = try parseHistory(value)
                try await persist(task) { $0.historyPolicy = policy }
            },
            historyLimit("sync.historyDays", "保留天数", historyDays, 30, read: { $0.days }, write: { $0.days = $1 }),
            historyLimit("sync.historyVersions", "最多版本数", historyVersions, 20, read: { $0.versions }, write: { $0.versions = $1 }),
            historyLimit("sync.historyMB", "空间上限 MB", historySizes, 5000, read: historyMegabytes,
                         write: { $0.bytes = Int64($1) * 1_000_000 })
        ]
    }

    private static let syncIntervals = [60, 300, 900, 1800, 3600]
    private static let historyDays = [7, 14, 30, 60, 90, 180, 365]
    private static let historyVersions = [1, 5, 10, 20, 50, 100]
    private static let historySizes = [500, 1000, 5000, 10000, 50000]

    private static func historyMegabytes(_ policy: FileSyncHistoryPolicy) -> Int? {
        guard policy.bytes.isMultiple(of: 1_000_000) else { return nil }
        return Int(policy.bytes / 1_000_000)
    }

    private static func parseHistory(_ value: AIConfigValue) throws -> FileSyncHistoryPolicy? {
        if value == .string("off") { return nil }
        guard case .string(let text) = value else { throw AIChatToolError.invalidCall }
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 3, let days = Int(parts[0]), let count = Int(parts[1]), let mb = Int(parts[2]),
              historyDays.contains(days), historyVersions.contains(count), historySizes.contains(mb),
              text == "\(days),\(count),\(mb)" else { throw AIChatToolError.invalidCall }
        return FileSyncHistoryPolicy(days: days, versions: count, bytes: Int64(mb) * 1_000_000)
    }
}
