import Foundation

/// A read-only index into one complete dry run. Paths are the strings printed
/// by rsync, never filesystem paths to resolve or instructions to execute.
nonisolated struct FileSyncDirectoryReview: Sendable {
    static let pageSize = FileSyncPreview.pageSize

    enum Sort: String, CaseIterable, Sendable {
        case risk = "删除与覆盖优先", size = "源文件大小", count = "变更项数"
    }

    struct Group: Identifiable, Sendable {
        enum Kind: Sendable { case root, directory, other }

        let id: Int
        let kind: Kind
        let title: String
        fileprivate var adds = 0, replacements = 0, deletions = 0, metadata = 0
        fileprivate var offsets: [Int] = []
        private(set) var knownFiles = 0
        private(set) var knownBytes: Int64?

        var count: Int { offsets.count }

        // Avoid retaining one dictionary per directory in large previews.
        var counts: [FileSyncPreview.Kind: Int] {
            [.add: adds, .replace: replacements, .delete: deletions, .metadata: metadata]
        }

        fileprivate mutating func append(_ change: FileSyncPreview.Change, at offset: Int) {
            offsets.append(offset)
            switch change.kind {
            case .add: adds += 1
            case .replace: replacements += 1
            case .delete: deletions += 1
            case .metadata: metadata += 1
            }
            if let bytes = change.bytes {
                // FileSyncPreview has checked nonnegative sizes and the full sum.
                knownFiles += 1
                knownBytes = (knownBytes ?? 0) + bytes
            }
        }

        fileprivate func precedes(_ other: Self, by sort: Sort) -> Bool {
            switch sort {
            case .risk:
                if deletions != other.deletions { return deletions > other.deletions }
                if replacements != other.replacements { return replacements > other.replacements }
            case .size:
                if knownBytes != other.knownBytes { return (knownBytes ?? -1) > (other.knownBytes ?? -1) }
            case .count:
                if count != other.count { return count > other.count }
            }
            return id < other.id
        }
    }

    struct Page<Row: Sendable>: Sendable {
        let rows: [Row]
        let index, pages, count: Int

        fileprivate init(_ number: Int, offsets: [Int], in source: [Row]) {
            count = offsets.count
            pages = max(1, (count + pageSize - 1) / pageSize)
            index = min(max(0, number), pages - 1)
            rows = offsets.dropFirst(index * pageSize).prefix(pageSize).map { source[$0] }
        }
    }

    let id = UUID()
    private let changes: [FileSyncPreview.Change]
    private let groups: [Group]
    private let orders: [Sort: [Int]]
    var groupCount: Int { groups.count }
    var changeCount: Int { changes.count }

    func page(_ number: Int, sort: Sort) -> Page<Group> {
        Page(number, offsets: orders[sort] ?? [], in: groups)
    }

    func group(_ id: Int) -> Group? {
        guard id > 0, id <= groups.count else { return nil }
        return groups[id - 1]
    }

    func details(_ number: Int, groupID: Int) -> Page<FileSyncPreview.Change>? {
        guard let group = group(groupID) else { return nil }
        return Page(number, offsets: group.offsets, in: changes)
    }

    @concurrent static func build(_ preview: FileSyncPreview) async throws -> Self {
        try Task.checkCancellation()
        let groups = try groupChanges(preview.changes)
        var orders: [Sort: [Int]] = [:]
        for sort in Sort.allCases {
            try Task.checkCancellation()
            orders[sort] = try groups.indices.sorted { left, right in
                try Task.checkCancellation()
                return groups[left].precedes(groups[right], by: sort)
            }
        }
        try Task.checkCancellation()
        // Share the preview's immutable array. Only indices are copied or sorted.
        return Self(changes: preview.changes, groups: groups, orders: orders)
    }

    private static func groupChanges(_ changes: [FileSyncPreview.Change]) throws -> [Group] {
        var indices: [Key: Int] = [:]
        var groups: [Group] = []
        for (offset, change) in changes.enumerated() {
            try Task.checkCancellation()
            let key = try Key(change.path)
            let index: Int
            if let existing = indices[key] {
                index = existing
            } else {
                index = groups.count
                indices[key] = index
                groups.append(key.group(id: index + 1))
            }
            // Changes already put removals and replacements first. The original
            // rsync line IDs do not describe the order the user saw in the preview.
            groups[index].append(change, at: offset)
        }
        return groups
    }

    // String equality folds canonical Unicode equivalents. Use exact UTF-8 and
    // detect separators even when followed by a combining mark.
    private enum Key: Hashable {
        case root, directory(Data), other

        init(_ path: String) throws {
            for (index, scalar) in path.unicodeScalars.enumerated() {
                if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                if scalar.properties.generalCategory == .control || scalar.properties.isBidiControl ||
                    scalar == "\u{2028}" || scalar == "\u{2029}" {
                    self = .other
                    return
                }
            }
            var raw = path.utf8[...]
            if raw.starts(with: [46, 47]) { raw = raw.dropFirst(2) }
            guard !raw.isEmpty else { self = .other; return }
            var key = Key.root
            while !raw.isEmpty {
                let part = raw.prefix { $0 != 47 }
                guard !part.isEmpty, !part.elementsEqual(".".utf8), !part.elementsEqual("..".utf8) else {
                    self = .other
                    return
                }
                guard part.endIndex != raw.endIndex else { break }
                if case .root = key { key = .directory(Data(part)) }
                raw = raw.dropFirst(part.count + 1)
            }
            self = key
        }

        func group(id: Int) -> Group {
            switch self {
            case .root: Group(id: id, kind: .root, title: "根目录文件")
            case .other: Group(id: id, kind: .other, title: "其他路径")
            case .directory(let bytes):
                Group(id: id, kind: .directory, title: display(String(decoding: bytes, as: UTF8.self)) + "/")
            }
        }
    }

    /// Keep display-only escaping distinct from rsync's literal backslash syntax.
    /// The full original string remains in the preview regardless of display size.
    /// Long values are escaped from both ends so a large path does not require
    /// traversing its omitted middle, and neither a scalar nor an escape token
    /// is ever split by the bound.
    static func display(_ path: String) -> String {
        let limit = 4_096
        let marker = "…（中间已截短）"
        let sideLimit = (limit - marker.utf8.count) / 2
        let scalars = path.unicodeScalars

        func escaped(_ scalar: Unicode.Scalar) -> String {
            let properties = scalar.properties
            if scalar == "\\" { return "\\\\" }
            if properties.isBidiControl || properties.isDefaultIgnorableCodePoint ||
                (properties.isWhitespace && scalar != " ") ||
                [.control, .format, .nonspacingMark, .enclosingMark, .unassigned, .privateUse].contains(properties.generalCategory) {
                return "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            }
            return String(scalar)
        }

        func suffix() -> String {
            var tokens: [String] = []
            var remaining = sideLimit
            for scalar in scalars.reversed() {
                let token = escaped(scalar)
                guard token.utf8.count <= remaining else { break }
                tokens.append(token)
                remaining -= token.utf8.count
            }
            return tokens.reversed().joined()
        }

        // Save the last whole token boundary that leaves room for the suffix.
        // Only pay for a marker and a reverse pass if the full budget overflows.
        var output = ""
        var head = ""
        for scalar in scalars {
            let token = escaped(scalar)
            let count = output.utf8.count + token.utf8.count
            if count > limit { return head + marker + suffix() }
            if output.utf8.count <= sideLimit, count > sideLimit { head = output }
            output += token
        }
        return output
    }
}
