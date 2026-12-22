import Foundation

struct RunnerRun: Identifiable, Codable, Equatable {
    enum Result: String, Codable {
        case completed, stopped, failed, launchFailed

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

struct RunnerHistorySelection {
    // nil follows the most recent run until the user makes an explicit selection.
    private var ids: [UUID]?

    func selected(in runs: [RunnerRun]) -> [RunnerRun] {
        guard let ids else { return Array(runs.prefix(1)) }
        return runs.filter { ids.contains($0.id) }
    }

    mutating func toggle(_ id: UUID, in runs: [RunnerRun]) {
        let current = selected(in: runs).map(\.id)
        if current.contains(id) { ids = current.filter { $0 != id } }
        else { ids = current.count == 2 ? [id] : current + [id] }
    }
}

extension RunnerPersistence {
    var historyURL: URL { fileURL.appendingPathExtension("runs.json") }
}
