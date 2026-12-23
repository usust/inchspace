import Foundation

/// A skipped path is counted once, even if both sides skipped it. The reasons
/// can differ, so each side needs its own index as well as the union.
nonisolated struct DirectorySkippedReview: Identifiable, Sendable {
    static let pageSize = DirectoryComparison.Page.size

    enum Scope: String, CaseIterable, Sendable {
        case either = "任一侧", a = "A 侧", b = "B 侧"
    }

    enum Reason: String, CaseIterable, Sendable {
        case link = "符号链接"
        case package = "应用或文档包"
        case special = "特殊文件"
        case volume = "其他挂载卷"
        case placeholder = "未下载的占位项"
        case other = "其他原因"
    }

    private struct Selection: Hashable {
        let scope: Scope
        let reason: Reason?
    }

    let id = UUID()
    let total: Int
    let aOnly: Int
    let bOnly: Int
    let both: Int
    private let rows: [DirectoryComparison.Row]
    private let offsets: [Selection: [Int]]

    static func reason(_ item: DirectoryComparison.Item?) -> Reason? {
        guard case let .skipped(value) = item else { return nil }
        return Reason(rawValue: value) ?? .other
    }

    init(rows: [DirectoryComparison.Row]) throws {
        try Task.checkCancellation()
        self.rows = rows
        var offsets: [Selection: [Int]] = [:]
        var left = 0, right = 0, shared = 0
        for (index, row) in rows.enumerated() {
            try Task.checkCancellation()
            guard row.kind == .skipped else { continue }
            let a = Self.reason(row.a), b = Self.reason(row.b)
            offsets[Selection(scope: .either, reason: nil), default: []].append(index)
            if let a {
                offsets[Selection(scope: .a, reason: nil), default: []].append(index)
                offsets[Selection(scope: .a, reason: a), default: []].append(index)
                offsets[Selection(scope: .either, reason: a), default: []].append(index)
            }
            if let b {
                offsets[Selection(scope: .b, reason: nil), default: []].append(index)
                offsets[Selection(scope: .b, reason: b), default: []].append(index)
                if b != a { offsets[Selection(scope: .either, reason: b), default: []].append(index) }
            }
            if a == nil { right += 1 }
            else if b == nil { left += 1 }
            else { shared += 1 }
        }
        self.offsets = offsets
        total = left + right + shared
        aOnly = left
        bOnly = right
        both = shared
        try Task.checkCancellation()
    }

    func count(_ scope: Scope, reason: Reason? = nil) -> Int {
        offsets[Selection(scope: scope, reason: reason)]?.count ?? 0
    }

    func page(_ number: Int, scope: Scope, reason: Reason?) -> DirectoryComparison.Page {
        guard let matches = offsets[Selection(scope: scope, reason: reason)] else { return .empty }
        let pages = (matches.count + Self.pageSize - 1) / Self.pageSize
        let index = min(max(0, number), pages - 1)
        let selected = matches.dropFirst(index * Self.pageSize).prefix(Self.pageSize).map { rows[$0] }
        return DirectoryComparison.Page(rows: selected, index: index, pages: pages, count: matches.count)
    }
}
