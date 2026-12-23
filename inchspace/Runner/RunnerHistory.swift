import Foundation

struct RunnerRun: Identifiable, Codable, Equatable {
    enum Result: String, Codable, CaseIterable {
        case completed, stopped, failed, launchFailed

        var isFailure: Bool { self == .failed || self == .launchFailed }

        var title: String {
            switch self {
            case .completed: "已完成"
            case .stopped: "已停止"
            case .failed: "运行失败"
            case .launchFailed: "启动失败"
            }
        }
    }

    var id = UUID()
    let taskID: UUID
    let startedAt: Date
    let finishedAt: Date
    let exitCode: Int32?
    let result: Result
    var output: String?
    var duration: TimeInterval { max(0, finishedAt.timeIntervalSince(startedAt)) }

    /// Derive hints from the outcome only. Arbitrary commands, environment variables and errors stay out of history.
    var hint: String? {
        switch result {
        case .failed:
            switch exitCode {
            case 126: "无法执行命令，请检查权限"
            case 127: "找不到命令，请检查运行环境"
            default: "进程异常结束"
            }
        case .launchFailed: "请检查工作目录和运行环境"
        default: nil
        }
    }
}

struct RunnerHistory: Codable, Equatable {
    static let totalLimit = 200
    static let taskLimit = 30
    static let outputLimit = 16 * 1024
    static let lineLimit = 100
    private(set) var records: [RunnerRun] = []
    private(set) var retaining: Set<UUID> = []

    func runs(_ id: UUID) -> [RunnerRun] { records.filter { $0.taskID == id } }

    mutating func record(_ run: RunnerRun) {
        var value = run
        value.output = permittedOutput(for: run)
        records.insert(value, at: 0)
        var count = 0
        records.removeAll { item in
            guard item.taskID == run.taskID else { return false }
            count += 1
            return count > Self.taskLimit
        }
        if records.count > Self.totalLimit { records.removeLast(records.count - Self.totalLimit) }
    }

    private func permittedOutput(for run: RunnerRun) -> String? {
        guard retaining.contains(run.taskID), let output = run.output else { return nil }
        var tail = RunnerOutputTail()
        tail.append(output)
        return tail.text
    }

    mutating func retainOutput(_ keep: Bool, for id: UUID) {
        if keep { retaining.insert(id) }
        else {
            retaining.remove(id)
            for index in records.indices where records[index].taskID == id { records[index].output = nil }
        }
    }

    mutating func clear(_ taskID: UUID?) {
        records.removeAll { taskID == nil || $0.taskID == taskID }
    }

    static func load(from url: URL, taskIDs: Set<UUID>) throws -> Self {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return Self() }
        var value = try JSONDecoder().decode(Self.self, from: data)
        guard value.records.count <= totalLimit, Set(value.records.map(\.id)).count == value.records.count,
              Dictionary(grouping: value.records, by: \.taskID).values.allSatisfy({ $0.count <= taskLimit }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        value.records.removeAll { !taskIDs.contains($0.taskID) }
        value.retaining.formIntersection(taskIDs)
        for index in value.records.indices {
            value.records[index].output = value.permittedOutput(for: value.records[index])
        }
        return value
    }
}

/// Only attached to a process if the user opted in before it started. Never include earlier sessions.
struct RunnerOutputTail {
    private var bytes = Data()

    mutating func append(_ output: String) {
        bytes.append(contentsOf: output.utf8.suffix(RunnerHistory.outputLimit))
        if bytes.count > RunnerHistory.outputLimit { bytes = Data(bytes.suffix(RunnerHistory.outputLimit)) }
    }

    var text: String? {
        guard !bytes.isEmpty else { return nil }
        // If the byte cap cut through a UTF-8 scalar, skip its remaining continuation bytes.
        let complete = bytes.drop { ($0 & 0xc0) == 0x80 }
        var lines = String(decoding: complete, as: UTF8.self).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.last?.isEmpty == true { lines.removeLast() }
        var retained = lines.suffix(RunnerHistory.lineLimit)
        while retained.last?.isEmpty == true { retained.removeLast() }
        let result = retained.joined(separator: "\n")
        return result.isEmpty ? nil : result
    }
}

/// Result filters affect the list and comparison only. Clearing always covers the entire task scope.
struct RunnerHistoryResults {
    fileprivate let scope: [RunnerRun]
    let runs: [RunnerRun]
    let filtered: Bool

    init(history: RunnerHistory, taskID: UUID?, result: RunnerRun.Result?) {
        scope = taskID.map { history.runs($0) } ?? history.records
        filtered = result != nil
        if let result { runs = scope.filter { $0.result == result } }
        else { runs = scope }
    }

    var total: Int { scope.count }
    var hidden: Int { total - runs.count }
    var countText: String { filtered ? "匹配 \(runs.count) 条，共 \(total) 条" : "共 \(total) 条" }
}

/// Derive labels from the complete library so changing a filter never renumbers duplicate tasks.
struct RunnerHistoryTaskNames {
    private var names: [UUID: String] = [:]

    init(tasks: [RunnerTask], groups: [RunnerTaskGroup]) {
        let groupNames = Dictionary(groups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var counts: [String: Int] = [:]
        for task in tasks { counts[task.name.lowercased(), default: 0] += 1 }
        let entries = tasks.map { task in
            let duplicate = counts[task.name.lowercased(), default: 0] > 1
            let group = task.groupID.flatMap { groupNames[$0] } ?? RunnerTaskGroup.ungroupedName
            return WorkspaceEntry(id: .task(task.id), title: task.name, subtitle: duplicate ? group : "")
        }
        for entry in WorkspaceEntry.distinguished(entries) {
            guard case let .task(id) = entry.id else { continue }
            names[id] = entry.subtitle.isEmpty ? entry.title : "\(entry.title) · \(entry.subtitle)"
        }
    }

    subscript(id: UUID) -> String? { names[id] }
}

/// A confirmation keeps only IDs, display names and counts, never a copy of retained output.
struct RunnerHistoryClearRequest: Equatable {
    let taskID: UUID?
    let name: String
    let result: RunnerRun.Result?
    let recordIDs: [UUID]
    let hidden: Int
    let historyUnreadable: Bool

    init?(store: RunnerStore, taskID: UUID?, result: RunnerRun.Result?) {
        if let taskID {
            guard !store.historyUnreadable,
                  let label = RunnerHistoryTaskNames(tasks: store.tasks, groups: store.taskGroups)[taskID] else { return nil }
            name = label
        } else { name = "全部任务" }
        let results = RunnerHistoryResults(history: store.history, taskID: taskID, result: result)
        guard results.total > 0 || store.historyUnreadable else { return nil }
        self.taskID = taskID
        self.result = result
        recordIDs = results.scope.map(\.id)
        hidden = results.hidden
        historyUnreadable = store.historyUnreadable
    }

    func isCurrent(store: RunnerStore, taskID: UUID?, result: RunnerRun.Result?) -> Bool {
        self == Self(store: store, taskID: taskID, result: result)
    }

    var title: String {
        if historyUnreadable { return "重置全部任务的运行历史？" }
        return taskID == nil ? "清空全部任务的运行历史？" : "清空“\(name)”的全部运行历史？"
    }

    var message: String {
        if historyUnreadable {
            return "无法读取原历史文件。重置会覆盖全部任务的历史记录、已保留的输出和输出保留设置。此操作无法撤销。"
        }
        let total = recordIDs.count
        let visible = hidden > 0 ? "当前显示 \(total - hidden) 条。" : ""
        let extra = hidden > 0 ? "（含未匹配的 \(hidden) 条）" : ""
        return "\(visible)将清空全部 \(total) 条记录\(extra)及其保留的输出。若任务仍在运行，本次输出也不会保留。不会停止任务或清空实时日志。"
    }
}

struct RunnerHistorySelection {
    // nil follows the most recent run until the user makes an explicit selection.
    private var ids: [UUID]?

    func selected(in runs: [RunnerRun]) -> [RunnerRun] {
        guard let ids else { return Array(runs.prefix(1)) }
        return runs.filter { ids.contains($0.id) }
    }

    /// The list is newest first. Keep the older run on the left throughout both views.
    func chronological(in runs: [RunnerRun]) -> [RunnerRun] {
        selected(in: runs).reversed().sorted { $0.finishedAt < $1.finishedAt }
    }

    mutating func select(_ id: UUID, in runs: [RunnerRun]) -> Bool {
        guard runs.contains(where: { $0.id == id }) else { return false }
        ids = [id]
        return true
    }

    mutating func toggle(_ id: UUID, in runs: [RunnerRun]) {
        guard runs.contains(where: { $0.id == id }) else { return }
        let current = selected(in: runs).map(\.id)
        if current.contains(id) { ids = current.filter { $0 != id } }
        else { ids = current.count == 2 ? [id] : current + [id] }
    }

    mutating func reconcile(in runs: [RunnerRun]) {
        // A deliberate empty selection stays empty. Resume following only after every selected run aged out.
        guard let ids, !ids.isEmpty else { return }
        let remaining = ids.filter { id in runs.contains { $0.id == id } }
        if remaining.count != ids.count { self.ids = remaining.isEmpty ? nil : remaining }
    }
}

/// Only the selected IDs survive presentation. Look up authorization and output in the live history.
struct RunnerOutputRequest: Identifiable, Equatable {
    let earlier: UUID
    let later: UUID
    var id: [UUID] { [earlier, later] }

    init?(selection: RunnerHistorySelection, visible: [RunnerRun]) {
        let pair = selection.chronological(in: visible)
        guard pair.count == 2, pair[0].id != pair[1].id else { return nil }
        earlier = pair[0].id
        later = pair[1].id
    }

    struct Fragment: Equatable {
        let name: String
        let finishedAt: Date
        let result: RunnerRun.Result
        let bytes: Data
    }

    struct Pair: Equatable {
        let left: Fragment
        let right: Fragment

        func compare() async throws -> RemoteTextDifference {
            try Task.checkCancellation()
            return try await RemoteTextDifference.compare(remote: left.bytes, local: right.bytes)
        }
    }

    func resolve(history: RunnerHistory, names: RunnerHistoryTaskNames) -> Pair? {
        func fragment(_ id: UUID) -> Fragment? {
            guard let run = history.records.first(where: { $0.id == id }), history.retaining.contains(run.taskID),
                  let name = names[run.taskID], let text = run.output, !text.isEmpty else { return nil }
            return Fragment(name: name, finishedAt: run.finishedAt, result: run.result, bytes: Data(text.utf8))
        }
        guard let left = fragment(earlier), let right = fragment(later) else { return nil }
        return Pair(left: left, right: right)
    }
}

extension RunnerPersistence {
    var historyURL: URL { fileURL.appendingPathExtension("runs.json") }
}
