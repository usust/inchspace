import Foundation

enum FileSyncMode: String, CaseIterable, Identifiable {
    case scheduled, realtime
    var id: String { rawValue }
    var title: String { self == .scheduled ? "定时同步" : "实时同步" }
}

struct FileSyncRealtimeConfiguration: Codable, Equatable {
    var executable = "/usr/local/bin/inchspace-sync-watch"
    var debounceMilliseconds = 800
}

struct FileSyncTask: Identifiable, Codable, Equatable {
    var id = UUID()
    var name = ""
    var serverID: UUID
    var remotePath = ""
    var localPath = ""
    var localBookmark: Data?
    var interval: TimeInterval = 300
    var excludes = ""
    var deletesLocalFiles = false
    var enabled = true
    var lastAttempt: Date?
    var lastSuccess: Date?
    var log = "尚未同步"
    // Absent in older configurations: preserve scheduled behavior when decoding.
    var realtime: FileSyncRealtimeConfiguration?
    // Only automatic schedules resumed through a confirmation card carry this restriction.
    var approvedTarget: FileSyncTransferTarget?
    // Optional so pre-history schedules keep their exact behavior and approval digest.
    var historyPolicy: FileSyncHistoryPolicy?
    var lastDuration: TimeInterval?
    var lastChangeCount: Int?

    var nextScheduledSync: Date? {
        enabled ? lastAttempt?.addingTimeInterval(mode == .realtime ? 60 : interval) : nil
    }

    var mode: FileSyncMode {
        get { realtime == nil ? .scheduled : .realtime }
        set { realtime = newValue == .realtime ? (realtime ?? FileSyncRealtimeConfiguration()) : nil }
    }

    var lastFailure: String? { log.hasPrefix("同步失败：") ? String(log.dropFirst("同步失败：".count)) : nil }

    var planLabel: String { "\(mode.title) · \(enabled ? "已启用" : "已暂停")" }

    enum ResultState: String {
        case running = "同步中", reviewing = "待确认身份", failed = "同步失败", cancelled = "已取消"
        case succeeded = "同步成功", waiting = "等待首次同步", notRun = "尚未同步", unknown = "结果未知"

        var severity: AppSeverity {
            switch self {
            case .running: .inProgress
            case .reviewing: .pending
            case .failed: .error
            case .succeeded: .success
            case .unknown: .unknown
            case .cancelled, .waiting, .notRun: .neutral
            }
        }
    }

    func resultState(running: Bool, awaitingTrust: Bool) -> ResultState {
        if running { return .running }
        if awaitingTrust { return .reviewing }
        if lastFailure != nil { return .failed }
        if log.hasPrefix("同步已取消") { return .cancelled }
        if let lastSuccess, lastSuccess >= (lastAttempt ?? .distantPast) { return .succeeded }
        if lastAttempt != nil { return .unknown }
        return enabled ? .waiting : .notRun
    }

    func source(for server: Server) -> FileSyncTask {
        var source = self
        let host = server.host.contains(":") ? "[\(server.host)]" : server.host
        let path = remotePath.hasSuffix("/") ? remotePath : remotePath + "/"
        source.remotePath = "\(server.user)@\(host):\(Self.shellQuote(path))"
        return source
    }

    var duplicateDraft: FileSyncTask {
        var draft = self
        draft.id = UUID()
        draft.name += " 副本"
        draft.localPath = ""
        draft.localBookmark = nil
        draft.approvedTarget = nil
        draft.lastAttempt = nil
        draft.lastSuccess = nil
        draft.lastDuration = nil
        draft.lastChangeCount = nil
        draft.log = "尚未同步"
        return draft
    }

    var validationError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请输入任务名称。" }
        if !remotePath.hasPrefix("/") || remotePath.contains(where: { $0.isNewline || $0 == "\0" }) {
            return "远程目录必须是绝对路径，且不能包含换行符。"
        }
        if !localPath.hasPrefix("/") || localPath == "/" || localBookmark == nil { return "请选择本地保存文件夹，不能使用磁盘根目录。" }
        if !interval.isFinite || interval < 60 { return "同步间隔至少为 1 分钟。" }
        if let historyPolicy, !historyPolicy.valid { return "请检查历史版本的保留天数、数量和空间上限。" }
        if let realtime {
            if !realtime.executable.hasPrefix("/") || realtime.executable.contains(where: { $0.isNewline || $0 == "\0" }) {
                return "监听程序必须使用有效的远程绝对路径。"
            }
            if !(200...5000).contains(realtime.debounceMilliseconds) { return "变更合并时间应在 200～5000 毫秒之间。" }
        }
        return nil
    }

    nonisolated static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // The remote source is supplied by the service after resolving the server.
    static func arguments(_ task: FileSyncTask, destination: String, ssh: [String], preview: Bool = false) -> [String] {
        var args = ["-rt", "--itemize-changes"]
        if preview {
            args += ["--dry-run", "--8-bit-output", "--out-format=\(FileSyncPreview.prefix)%i|%l|%n"]
        } else { args.append("--stats") }
        args += ["--timeout=60", "-e", ssh.map(shellQuote).joined(separator: " ")]
        // Files may be rewritten with the same size within a single timestamp second.
        if task.mode == .realtime { args.append("--checksum") }
        for pattern in task.excludes.split(whereSeparator: \.isNewline) where !pattern.isEmpty {
            args += ["--exclude", String(pattern)]
        }
        if task.deletesLocalFiles { args += ["--delete-after"] }
        args += ["--", task.remotePath, destination.hasSuffix("/") ? destination : destination + "/"]
        return args
    }
}

extension Notification.Name {
    static let inchspaceCreateFileSync = Notification.Name("inchspace.createFileSync")
}

struct FileSyncDraftRequest {
    let serverID: UUID
    let remotePath: String
}
