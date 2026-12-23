import Darwin
import Foundation

/// A path key is the original relative path returned by the filesystem. Swift
/// String equality would collapse different Unicode spellings on some volumes.
nonisolated enum DirectoryComparison {
    enum Side: String, CaseIterable, Sendable { case a = "A", b = "B" }

    enum Item: Equatable, Sendable {
        case file(bytes: Int64, seconds: Int64, nanoseconds: Int)
        case directory
        case skipped(String)

        var skipped: Bool {
            if case .skipped = self { return true }
            return false
        }
    }

    typealias Tree = [Data: Item]

    struct Snapshots: Sendable {
        let a: Tree
        let b: Tree
    }

    enum Filter: String, CaseIterable, Sendable {
        case differences = "全部差异", onlyA = "仅 A", onlyB = "仅 B", changed = "属性不同"
        case skipped = "未比较", same = "属性相同", all = "全部"

        func includes(_ kind: Self) -> Bool {
            switch self {
            case .all: true
            case .differences: kind == .onlyA || kind == .onlyB || kind == .changed
            default: self == kind
            }
        }
    }

    struct Row: Identifiable, Sendable {
        let id: Data
        let path: String
        let a: Item?
        let b: Item?
        let kind: Filter

        fileprivate init(id: Data, a: Item?, b: Item?) {
            self.id = id
            path = displayPath(id)
            // Never pass an unrecognized scanner message through to a detail or review view.
            self.a = DirectorySkippedReview.reason(a).map { .skipped($0.rawValue) } ?? a
            self.b = DirectorySkippedReview.reason(b).map { .skipped($0.rawValue) } ?? b
            if a?.skipped == true || b?.skipped == true { kind = .skipped }
            else if a == nil { kind = .onlyB }
            else if b == nil { kind = .onlyA }
            else { kind = a == b ? .same : .changed }
        }

        var title: String {
            switch (kind, a, b) {
            case (.same, .directory, .directory): "同为目录"
            case let (.changed, .file(left, ls, ln), .file(right, rs, rn)):
                if left == right { "修改时间不同" }
                else if ls == rs && ln == rn { "大小不同" }
                else { "大小和修改时间不同" }
            case (.changed, _, _): "类型不同"
            default: kind.rawValue
            }
        }
    }

    struct Page: Sendable {
        static let size = 100
        static let empty = Page(rows: [], index: 0, pages: 1, count: 0)
        let rows: [Row]
        let index: Int
        let pages: Int
        let count: Int
    }

    struct Report: Sendable {
        let date: Date
        let sizes: DirectorySizeReview
        let skipped: DirectorySkippedReview
        private let rows: [Row]
        private let counts: [Filter: Int]

        @concurrent static func compare(_ snapshots: Snapshots, date: Date = .now) async throws -> Self {
            try Task.checkCancellation()
            let keys = try Set(snapshots.a.keys).union(snapshots.b.keys).sorted { lhs, rhs in
                try Task.checkCancellation()
                return pathPrecedes(lhs, rhs)
            }
            var rows: [Row] = []
            var counts: [Filter: Int] = [:]
            var excluded = Set<Data>()
            rows.reserveCapacity(keys.count)
            for key in keys {
                try Task.checkCancellation()
                // Both trees contain a row for every traversed directory. A parent
                // always sorts before its children. Propagate a skipped parent to
                // descendants in the *other* tree without affecting sibling names.
                if !excluded.isEmpty, let separator = key.lastIndex(of: 0x2F),
                   excluded.contains(key[..<separator]) {
                    excluded.insert(key)
                    continue
                }
                let row = Row(id: key, a: snapshots.a[key], b: snapshots.b[key])
                if row.kind == .skipped { excluded.insert(key) }
                counts[row.kind, default: 0] += 1
                rows.append(row)
            }
            let sizes = try DirectorySizeReview(rows: rows)
            let skipped = try DirectorySkippedReview(rows: rows)
            return Report(date: date, sizes: sizes, skipped: skipped, rows: rows, counts: counts)
        }

        func count(_ filter: Filter) -> Int {
            counts.reduce(0) { $0 + (filter.includes($1.key) ? $1.value : 0) }
        }

        @concurrent func page(_ number: Int, filter: Filter, query: String) async throws -> Page {
            try Task.checkCancellation()
            let matches = try rows.filter { row in
                try Task.checkCancellation()
                return filter.includes(row.kind) && (query.isEmpty || row.path.localizedStandardContains(query))
            }
            let pages = max(1, (matches.count + Page.size - 1) / Page.size)
            let index = min(max(number, 0), pages - 1)
            return Page(rows: Array(matches.dropFirst(index * Page.size).prefix(Page.size)),
                        index: index, pages: pages, count: matches.count)
        }
    }

    /// Sorting often compares thousands of siblings with the same long prefix.
    /// Compare their contiguous bytes directly, including sliced Data values.
    static func pathPrecedes(_ lhs: Data, _ rhs: Data) -> Bool {
        lhs.withUnsafeBytes { a in
            rhs.withUnsafeBytes { b in
                if let left = a.baseAddress, let right = b.baseAddress, !a.isEmpty, !b.isEmpty {
                    let result = memcmp(left, right, min(a.count, b.count))
                    if result != 0 { return result < 0 }
                }
                return a.count < b.count
            }
        }
    }

    /// Keep a filename on one line, including names with bidi overrides, tabs,
    /// or newlines. Double backslashes so a literal “\n” remains distinguishable.
    static func displayPath(_ key: Data) -> String {
        let text = String(decoding: key, as: UTF8.self)
        if text.utf8.allSatisfy({ (0x20...0x7E).contains($0) && $0 != 0x5C }) { return text }
        var result = ""
        result.reserveCapacity(key.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{2028}", "\u{2029}", "\u{061C}", "\u{200E}", "\u{200F}", "\u{202A}"..."\u{202E}", "\u{2066}"..."\u{2069}",
                 "\u{00}"..."\u{1F}", "\u{7F}"..."\u{9F}":
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
