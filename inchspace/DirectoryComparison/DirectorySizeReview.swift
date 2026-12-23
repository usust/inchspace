import Foundation

/// A read-only capacity index made from one completed directory comparison.
/// Values are logical file sizes from the two snapshots. No directory is read
/// again, and a hard link can therefore appear once for each path.
nonisolated struct DirectorySizeReview: Identifiable, Sendable {
    static let pageSize = DirectoryComparison.Page.size

    enum Direction: String, CaseIterable, Sendable {
        case increase = "B 较大"
        case decrease = "B 较小"
    }

    struct Total: Sendable, Equatable {
        let files: Int
        let bytes: Int128
    }

    let id = UUID()
    let a: Total
    let b: Total
    var difference: Int128 { b.bytes - a.bytes }
    let skippedCount: Int
    let totalRows: Int
    private let rows: [DirectoryComparison.Row]
    private let increase: [Int]
    private let decrease: [Int]

    init(rows: [DirectoryComparison.Row]) throws {
        try Task.checkCancellation()
        self.rows = rows
        totalRows = rows.count

        var skipped = 0
        var aFiles = 0
        var bFiles = 0
        var aBytes: Int128 = 0
        var bBytes: Int128 = 0
        var increases: [Int] = []
        var decreases: [Int] = []
        for (index, row) in rows.enumerated() {
            try Task.checkCancellation()
            guard row.canCompareSize else { skipped += 1; continue }
            if let bytes = row.a?.fileBytes {
                aFiles += 1
                aBytes += Int128(bytes)
            }
            if let bytes = row.b?.fileBytes {
                bFiles += 1
                bBytes += Int128(bytes)
            }
            guard let delta = row.sizeDifference, delta != 0 else { continue }
            if delta > 0 { increases.append(index) }
            else { decreases.append(index) }
        }

        a = Total(files: aFiles, bytes: aBytes)
        b = Total(files: bFiles, bytes: bBytes)
        skippedCount = skipped
        increase = try Self.sorted(increases, rows: rows)
        decrease = try Self.sorted(decreases, rows: rows)
        try Task.checkCancellation()
    }

    func count(_ direction: Direction) -> Int {
        switch direction {
        case .increase: increase.count
        case .decrease: decrease.count
        }
    }

    func page(_ number: Int, direction: Direction) -> DirectoryComparison.Page {
        let offsets: [Int] = switch direction {
        case .increase: increase
        case .decrease: decrease
        }
        let pages = max(1, (offsets.count + Self.pageSize - 1) / Self.pageSize)
        let index = min(max(number, 0), pages - 1)
        let selected = offsets.dropFirst(index * Self.pageSize).prefix(Self.pageSize).map { rows[$0] }
        return DirectoryComparison.Page(rows: selected, index: index, pages: pages, count: offsets.count)
    }

    private static func sorted(_ indexes: [Int], rows: [DirectoryComparison.Row]) throws -> [Int] {
        // Row order is already the original UTF-8 path order. Keep that order
        // as the stable tie breaker after sorting by absolute byte difference.
        var output = indexes
        try output.sort { lhs, rhs in
            try Task.checkCancellation()
            let left = abs(rows[lhs].sizeDifference ?? 0)
            let right = abs(rows[rhs].sizeDifference ?? 0)
            if left != right { return left > right }
            return lhs < rhs
        }
        return output
    }
}

nonisolated extension DirectoryComparison.Item {
    fileprivate var hasInvalidSize: Bool {
        if case let .file(bytes, _, _) = self { return bytes < 0 }
        return false
    }

    var fileBytes: Int64? {
        guard case let .file(bytes, _, _) = self, bytes >= 0 else { return nil }
        return bytes
    }
}

nonisolated extension DirectoryComparison.Row {
    fileprivate var canCompareSize: Bool {
        kind != .skipped && a?.hasInvalidSize != true && b?.hasInvalidSize != true
    }

    var sizeDifference: Int128? {
        guard canCompareSize else { return nil }
        let left = a?.fileBytes, right = b?.fileBytes
        guard left != nil || right != nil else { return nil }
        return Int128(right ?? 0) - Int128(left ?? 0)
    }
}
