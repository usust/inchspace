import Foundation

struct RunnerLogResults {
    /// Live logs only append and evict from the front. Watch both ends so a
    /// replacement at the 4,000-entry limit isn't mistaken for an unchanged list.
    struct Revision: Equatable {
        let search: String
        let errorsOnly: Bool
        let context: Bool
        let firstMatch: UUID?
        let lastEntry: UUID?
    }

    let entries: [RunnerLogEntry]
    let matches: [RunnerLogEntry]
    let total: Int
    let revision: Revision
    var filtered: Bool { revision.errorsOnly || !revision.search.isEmpty }

    init(logs: [RunnerLogEntry], search: String, errorsOnly: Bool = false, context: Bool = false) {
        let filtering = errorsOnly || !search.isEmpty
        total = logs.count
        matches = filtering ? logs.filter { entry in
            (!errorsOnly || entry.isError) && (search.isEmpty || entry.message.localizedCaseInsensitiveContains(search))
        } : []
        entries = !filtering || (context && !matches.isEmpty) ? logs : matches
        revision = Revision(search: search, errorsOnly: errorsOnly, context: context && filtering,
                            firstMatch: matches.first?.id, lastEntry: entries.last?.id)
    }

    var emptyMessage: String {
        if revision.errorsOnly {
            return revision.search.isEmpty ? "当前会话暂无错误输出。" : "没有匹配的错误输出。"
        }
        return filtered ? "没有匹配的日志。" : "任务运行后，日志会实时显示在这里。"
    }

    var countText: String { filtered ? "匹配 \(matches.count) 条，共 \(total) 条" : "共 \(total) 条" }
    var clearMessage: String {
        let hidden = total - entries.count
        let scope = hidden > 0 ? "，包括未匹配的 \(hidden) 条" : ""
        return "将清空当前会话的全部 \(total) 条日志\(scope)，以及确认前新增的日志。若本次运行已开启输出保留，只有清空后的输出可写入历史。不会停止任务或删除已完成的运行历史。"
    }
}

struct RunnerLogNavigation {
    enum Destination: Equatable { case match(UUID), latest(UUID) }

    var autoScroll = true
    var scrolling = false
    private(set) var awayFromBottom = false
    private var readingHistory = false
    private var selected: UUID?

    var following: Bool { autoScroll && !scrolling && !readingHistory && selected == nil }
    var showJump: Bool { awayFromBottom && !scrolling && !following }
    var showResume: Bool { !awayFromBottom && !scrolling && autoScroll && selected != nil }

    mutating func updateDistance(away: Bool) {
        awayFromBottom = away
        if !away && !scrolling { readingHistory = false }
    }

    mutating func finishScroll(away: Bool) {
        scrolling = false
        awayFromBottom = away
        readingHistory = away
        if !away { selected = nil }
    }

    func index(in results: RunnerLogResults) -> Int? {
        guard let selected else { return results.matches.indices.last }
        return results.matches.firstIndex { $0.id == selected } ?? results.matches.indices.first
    }

    mutating func move(by offset: Int, in results: RunnerLogResults) -> Destination? {
        guard let current = index(in: results), offset >= -current, offset < results.matches.count - current else { return nil }
        let id = results.matches[current + offset].id
        selected = id
        return .match(id)
    }

    mutating func latest(in results: RunnerLogResults) -> Destination? {
        readingHistory = false
        selected = nil
        return results.entries.last.map { .latest($0.id) }
    }

    mutating func update(from previous: RunnerLogResults.Revision, to results: RunnerLogResults) -> Destination? {
        let revision = results.revision
        guard let last = revision.lastEntry else {
            awayFromBottom = false
            return latest(in: results)
        }
        // Switching streams can remove a pinned middle match while both ends stay the same.
        if previous.search != revision.search || previous.errorsOnly != revision.errorsOnly ||
            (previous.firstMatch == nil && revision.firstMatch != nil) {
            let end = latest(in: results)
            if results.filtered && (revision.context || !autoScroll) { return move(by: 0, in: results) }
            return following ? end : nil
        }
        // A layout switch preserves the selected match. If eviction removed it,
        // index(in:) chooses the oldest match still available.
        if previous.context != revision.context { return move(by: 0, in: results) }
        if let selected, previous.firstMatch != revision.firstMatch, !results.matches.contains(where: { $0.id == selected }) {
            return move(by: 0, in: results)
        }
        return following ? .latest(last) : nil
    }
}
