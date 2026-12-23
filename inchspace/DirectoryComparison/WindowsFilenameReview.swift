import Foundation

/// A read-only review of one verified tree. Names and parent paths retain
/// their original bytes even when Swift would consider two strings equal.
nonisolated struct WindowsFilenameReview: Identifiable, Sendable {
    enum Filter: String, CaseIterable, Sendable {
        case risks = "全部风险"
        case forbidden = "禁用字符"
        case control = "控制字符"
        case trailing = "尾点或空格"
        case reserved = "保留设备名"
        case collision = "潜在重名"
        case skipped = "已跳过"
        case all = "全部条目"
    }

    struct Row: Identifiable, Sendable {
        let id: Data
        let path: String
        let item: DirectoryComparison.Item
        fileprivate(set) var risks: [Filter]
        fileprivate(set) var group: Int?
        fileprivate(set) var groupSize = 0

        var skipReason: String? {
            if case let .skipped(reason) = item { return reason }
            return nil
        }
    }

    struct Page: Sendable {
        static let size = DirectoryComparison.Page.size
        static let empty = Page(rows: [], index: 0, pages: 1, count: 0)
        let rows: [Row]
        let index: Int
        let pages: Int
        let count: Int
    }

    let id = UUID()
    var total: Int { rows.count }
    var checkedCount: Int { total - skippedCount }
    var riskCount: Int { count(.risks) }
    var skippedCount: Int { count(.skipped) }
    var groupCount: Int { groups.count }

    private let rows: [Row]
    private let offsets: [Filter: [Int]]
    private let groups: [[Int]]

    private struct SiblingKey: Hashable {
        let parent: Data
        let folded: [UInt8]
    }

    @concurrent static func build(_ tree: DirectoryComparison.Tree) async throws -> Self {
        try Task.checkCancellation()
        let entries = try tree.sorted { left, right in
            try Task.checkCancellation()
            return DirectoryComparison.pathPrecedes(left.key, right.key)
        }
        var rows: [Row] = []
        rows.reserveCapacity(entries.count)
        var siblings: [SiblingKey: [Int]] = [:]
        for (path, item) in entries {
            try Task.checkCancellation()
            let display = displayPath(path)
            if let reason = DirectorySkippedReview.reason(item) {
                rows.append(Row(id: path, path: display, item: .skipped(reason.rawValue), risks: []))
                continue
            }
            // Fold only the last component. Even colliding parent names refer
            // to distinct source directories with independent children.
            let start = path.lastIndex(of: 0x2F).map { path.index(after: $0) } ?? path.startIndex
            let name = analyze(path[start...])
            if !name.folded.isEmpty {
                let key = SiblingKey(parent: path[..<start], folded: name.folded)
                siblings[key, default: []].append(rows.count)
            }
            rows.append(Row(id: path, path: display, item: item, risks: name.risks))
        }

        // Both the group number and member order follow the first raw path.
        // Keep one list of offsets per group, even for a very large collision.
        let groups = try siblings.values.filter { $0.count > 1 }.sorted { lhs, rhs in
            try Task.checkCancellation()
            return lhs[0] < rhs[0]
        }
        for (index, members) in groups.enumerated() {
            for offset in members {
                try Task.checkCancellation()
                rows[offset].group = index + 1
                rows[offset].groupSize = members.count
                rows[offset].risks.append(.collision)
            }
        }

        var offsets: [Filter: [Int]] = [.all: Array(rows.indices)]
        for (index, row) in rows.enumerated() {
            try Task.checkCancellation()
            if row.item.skipped { offsets[.skipped, default: []].append(index) }
            if !row.risks.isEmpty { offsets[.risks, default: []].append(index) }
            for risk in row.risks { offsets[risk, default: []].append(index) }
        }
        try Task.checkCancellation()
        return Self(rows: rows, offsets: offsets, groups: groups)
    }

    func count(_ filter: Filter) -> Int { offsets[filter]?.count ?? 0 }

    func page(_ number: Int, filter: Filter = .risks) -> Page {
        page(number, offsets: offsets[filter] ?? [])
    }

    func page(_ number: Int, group: Int) -> Page {
        guard group > 0, group <= groups.count else { return .empty }
        return page(number, offsets: groups[group - 1])
    }

    private func page(_ number: Int, offsets: [Int]) -> Page {
        let pages = max(1, (offsets.count + Page.size - 1) / Page.size)
        let index = min(max(number, 0), pages - 1)
        let selected = offsets.dropFirst(index * Page.size).prefix(Page.size).map { rows[$0] }
        return Page(rows: selected, index: index, pages: pages, count: offsets.count)
    }

    private static let devices: Set<[UInt8]> = {
        let numbered = "123456789¹²³".flatMap { ["com\($0)", "lpt\($0)"] }
        return Set((["con", "prn", "aux", "nul"] + numbered).map { Array($0.utf8) })
    }()

    static func analyze(_ component: Data) -> (risks: [Filter], folded: [UInt8]) {
        var risks: [Filter] = []
        var folded = component.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
        if folded.contains(where: { "<>:\"/\\|?*".utf8.contains($0) }) { risks.append(.forbidden) }
        if folded.contains(where: { $0 < 0x20 }) { risks.append(.control) }
        while folded.last == 0x20 || folded.last == 0x2E { folded.removeLast() }
        if folded.count != component.count { risks.append(.trailing) }

        // Device names remain reserved before an extension, including spaces
        // just before the first dot. Leading spaces and non-ASCII spaces stay.
        var stem = folded.prefix { $0 != 0x2E }
        while stem.last == 0x20 { stem.removeLast() }
        if (3...5).contains(stem.count), devices.contains(Array(stem)) { risks.append(.reserved) }
        return (risks, folded)
    }

    /// Preserve the scanner's escaping for controls, bidi and backslashes.
    /// Make trailing ASCII spaces visible on every component, even ancestors.
    private static func displayPath(_ path: Data) -> String {
        let text = DirectoryComparison.displayPath(path)
        guard text.utf8.contains(0x20) else { return text }
        var result = ""
        result.reserveCapacity(path.count)
        var spaces = 0
        for scalar in text.unicodeScalars {
            if scalar == " " { spaces += 1; continue }
            if spaces > 0 {
                result += String(repeating: scalar == "/" ? "\\u{20}" : " ", count: spaces)
                spaces = 0
            }
            result.unicodeScalars.append(scalar)
        }
        result += String(repeating: "\\u{20}", count: spaces)
        return result
    }
}
