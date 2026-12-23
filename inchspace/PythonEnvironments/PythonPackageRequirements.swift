import Foundation

/// Checks exact pins against one successful read, without resolving packages or opening referenced files.
nonisolated enum PythonPackageRequirements {
    static let byteLimit = 2 * 1_024 * 1_024
    static let lineLimit = 10_000

    enum Filter: String, CaseIterable, Sendable {
        case all = "全部", missing = "缺少", different = "版本不同", conflict = "冲突"
        case same = "相同", extra = "额外", unsupported = "未支持"
    }

    struct Row: Identifiable, Sendable {
        let id: Int
        let kind: Filter
        let title: String
        let lines: [Int]
        let required: String?
        let installed: String?
        let reason: String?
        fileprivate let search: String
    }

    struct Page: Sendable {
        static let size = 100
        static let empty = Page(rows: [], index: 0, pages: 1, count: 0)
        let rows: [Row]
        let index: Int
        let pages: Int
        let count: Int
    }

    struct Report: Identifiable, Sendable {
        let id = UUID()
        let environmentID: UUID
        let snapshotID: UUID
        let revision: UUID
        let supportedLineCount: Int
        let unsupportedLineCount: Int
        fileprivate let rows: [Row]
        fileprivate let counts: [Filter: Int]

        func matches(_ snapshot: PythonPackageSnapshot, revision: UUID) -> Bool {
            environmentID == snapshot.environmentID && snapshotID == snapshot.id && self.revision == revision
        }

        func count(_ filter: Filter = .all) -> Int {
            filter == .all ? rows.count : counts[filter, default: 0]
        }

        @concurrent func page(_ number: Int, filter: Filter, query: String) async throws -> Page {
            try Task.checkCancellation()
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var matches: [Int] = []
            for index in rows.indices {
                try Task.checkCancellation()
                let row = rows[index]
                guard filter == .all || row.kind == filter, term.isEmpty || row.search.contains(term) else { continue }
                matches.append(index)
            }
            let pages = max(1, (matches.count + Page.size - 1) / Page.size)
            let index = min(max(number, 0), pages - 1)
            let visible = matches.dropFirst(index * Page.size).prefix(Page.size).map { rows[$0] }
            try Task.checkCancellation()
            return Page(rows: visible, index: index, pages: pages, count: matches.count)
        }
    }

    @concurrent static func check(_ text: String, against snapshot: PythonPackageSnapshot, revision: UUID) async throws -> Report {
        try Task.checkCancellation()
        guard text.utf8.count <= byteLimit else { throw Limit.bytes }
        let syntax = Syntax()
        var entries: [Entry] = []
        var indices: [String: Int] = [:]
        var supported = 0, unsupported = 0

        // First appearance in the input determines order. Environment-only entries follow in snapshot order.
        func index(for key: String) -> Int {
            if let index = indices[key] { return index }
            let index = entries.count
            indices[key] = index
            entries.append(Entry(title: key))
            return index
        }

        var continued = false
        try scan(text) { line, number in
            // A blank line or full-line comment consumes the next physical line but never
            // contributes a requirement or carries a continuation on to a later pin.
            guard !line.isEmpty, line.first != UInt8(ascii: "#") else {
                continued = false
                return
            }
            let continues = line.last == UInt8(ascii: "\\")
            let parsed: Result<Pin, Issue> = continued || continues ? .failure(.continuation) : syntax.parse(line)
            continued = continues
            switch parsed {
            case .success(let pin):
                let index = index(for: PythonPackageComparison.normalizedKey(pin.name))
                entries[index].lines.append(number)
                entries[index].required.append(pin)
                supported += 1
            case .failure(let issue):
                entries.append(Entry(title: "清单行未支持", lines: [number], issue: issue.rawValue))
                unsupported += 1
            }
        }

        // An empty or entirely unsupported input cannot identify even one extra package.
        if supported > 0 {
            for package in snapshot.packages {
                try Task.checkCancellation()
                guard syntax.validName(package.name) else {
                    entries.append(Entry(title: "环境条目 #\(package.id + 1)", issue: "环境中的分发包名称无效，未核对。"))
                    continue
                }
                let index = index(for: package.key)
                let version = syntax.validVersion(package.version) ? package.version : nil
                entries[index].installed.append(Pin(name: package.name, version: version))
            }
        }

        var rows: [Row] = []
        var counts: [Filter: Int] = [:]
        for entry in entries {
            try Task.checkCancellation()
            let row = entry.row(id: rows.count + 1)
            counts[row.kind, default: 0] += 1
            rows.append(row)
        }
        try Task.checkCancellation()
        return Report(environmentID: snapshot.environmentID, snapshotID: snapshot.id, revision: revision,
                      supportedLineCount: supported, unsupportedLineCount: unsupported, rows: rows, counts: counts)
    }

    private struct Pin: Hashable {
        let name: String
        let version: String?

        var label: String { version.map { "\(name) == \($0)" } ?? "\(name)（版本未知或未支持）" }
    }

    private struct Entry {
        let title: String
        var lines: [Int] = []
        var required: [Pin] = []
        var installed: [Pin] = []
        var issue: String?

        func row(id: Int) -> Row {
            let kind: Filter
            var reason = issue
            if issue != nil {
                kind = .unsupported
            } else if installed.count > 1 || required.contains(where: { $0.version != required.first?.version }) {
                kind = .conflict
                reason = "同一规范名在清单中指定了不同版本，或在环境中对应多个分发包。"
            } else if installed.isEmpty {
                kind = .missing
            } else if installed.first?.version == nil {
                kind = .unsupported
                reason = "环境中的版本未知或未支持，未核对。"
            } else if required.isEmpty {
                kind = .extra
            } else {
                kind = required.first?.version == installed.first?.version ? .same : .different
            }

            var seen = Set<Pin>()
            let pins = required.filter { seen.insert($0).inserted }
            let left = pins.isEmpty ? nil : pins.map(\.label).joined(separator: "、")
            let right = installed.isEmpty ? nil : installed.map(\.label).joined(separator: "、")
            // No unsupported source text, paths or unknown metadata are retained in the report or index.
            let fields: [String?] = [title, left, right, reason, kind.rawValue,
                                     lines.map(String.init).joined(separator: "、")]
            return Row(id: id, kind: kind, title: title, lines: lines, required: left, installed: right,
                       reason: reason, search: fields.compactMap { $0 }.joined(separator: "\n").lowercased())
        }
    }

    private enum Limit: LocalizedError {
        case bytes, lines, generatedBytes, generatedLines
        var errorDescription: String? {
            switch self {
            case .bytes: "依赖清单超过 2 MiB，请拆分后重试。"
            case .lines: "依赖清单超过 1 万行（含空行和注释），请拆分后重试。"
            case .generatedBytes: "固定版本清单超过 2 MiB，无法生成完整清单。"
            case .generatedLines: "固定版本清单超过 1 万行，无法生成完整清单。"
            }
        }
    }

    private enum Issue: String, Error {
        case syntax = "请每行只填写一项 名称==版本。"
        case reference = "不支持选项、地址和文件引用。"
        case qualifier = "不支持额外依赖、条件、通配符和行内注释。"
        case continuation = "不支持反斜线续行，请每行只填写一项名称和固定版本。"
        case name = "名称须以英文字母或数字开头、结尾，中间可用点、连字符或下划线。"
        case version = "请填写固定版本号，如 1.2.3 或 2.0rc1。"
        case length = "名称和版本分别最多支持 256 字节。"
    }

    private typealias Line = ArraySlice<UInt8>

    private static func scan(_ text: String, visit: (Line, Int) -> Void) throws {
        let bytes = Array(text.utf8)
        var start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        var number = 0
        while start < bytes.count {
            try Task.checkCancellation()
            number += 1
            guard number <= lineLimit else { throw Limit.lines }
            var end = start
            while end < bytes.count, bytes[end] != 10, bytes[end] != 13 {
                if end.isMultiple(of: 4096) { try Task.checkCancellation() }
                end += 1
            }
            visit(trim(bytes[start..<end]), number)
            guard end < bytes.count else { break }
            start = end + 1
            if bytes[end] == 13, start < bytes.count, bytes[start] == 10 { start += 1 }
        }
    }

    private static func trim(_ bytes: Line) -> Line {
        var start = bytes.startIndex, end = bytes.endIndex
        while start < end, bytes[start] == 32 || bytes[start] == 9 { start += 1 }
        while end > start, bytes[end - 1] == 32 || bytes[end - 1] == 9 { end -= 1 }
        return bytes[start..<end]
    }

    // Compile once per check. The expressions are local to the task, including for installed metadata.
    private struct Syntax {
        private let namePattern = #/[a-zA-Z0-9](?:[a-zA-Z0-9._-]*[a-zA-Z0-9])?/#
        // Common PEP 440 pins. Never canonicalize away case, leading zeros or local tags.
        private let versionPattern = #/(?:[0-9]+!)?[0-9]+(?:\.[0-9]+)*(?:(?:[aAbB]|[rR][cC])[0-9]+)?(?:\.[pP][oO][sS][tT][0-9]+)?(?:\.[dD][eE][vV][0-9]+)?(?:\+[a-zA-Z0-9]+(?:[._-][a-zA-Z0-9]+)*)?/#

        func validName(_ name: String) -> Bool {
            name.utf8.count <= 256 && name.wholeMatch(of: namePattern) != nil
        }

        func validVersion(_ version: String) -> Bool {
            version.utf8.count <= 256 && version.wholeMatch(of: versionPattern) != nil
        }

        func parse(_ line: Line) -> Result<Pin, Issue> {
            let equal = UInt8(ascii: "=")
            guard let separator = line.firstIndex(of: equal), separator + 1 < line.endIndex, line[separator + 1] == equal else {
                return .failure(issue(for: line, fallback: .syntax))
            }
            let left = trim(line[..<separator]), right = trim(line[(separator + 2)...])
            guard left.count <= 256, right.count <= 256 else { return .failure(.length) }
            let name = String(decoding: left, as: UTF8.self), version = String(decoding: right, as: UTF8.self)
            guard validName(name) else { return .failure(issue(for: line, fallback: .name)) }
            guard validVersion(version) else { return .failure(issue(for: line, fallback: .version)) }
            return .success(Pin(name: name, version: version))
        }

        private func issue(for line: Line, fallback: Issue) -> Issue {
            // Avoid multiple whole-line scans to refine the error for one oversized invalid pin.
            guard line.count <= 1024 else { return fallback }
            if line.first == UInt8(ascii: "-") || "@/\\".utf8.contains(where: line.contains) { return .reference }
            if "[;*#".utf8.contains(where: line.contains) { return .qualifier }
            return fallback
        }
    }
}

nonisolated extension PythonPackageRequirements {
    struct IssueRow: Identifiable, Sendable {
        let id: Int
        let reason: String
    }

    struct Pins: Sendable {
        let environmentID: UUID
        let snapshotID: UUID
        let total: Int
        let lines: [String]
        let issues: [IssueRow]
        let text: String?
    }

    /// A complete set of exact pins or a list of safe diagnostics. Never expose a partial list.
    @concurrent static func generate(from snapshot: PythonPackageSnapshot) async throws -> Pins {
        try Task.checkCancellation()
        let packages = snapshot.packages
        guard packages.count <= lineLimit else { throw Limit.generatedLines }
        let syntax = Syntax()
        var first: [String: Int] = [:]
        var reasons: [Int: String] = [:]
        var bytes = 0
        for (index, package) in packages.enumerated() {
            try Task.checkCancellation()
            guard syntax.validName(package.name) else {
                reasons[index] = "分发包名称无效或超过 256 字节。"
                continue
            }
            // A later spelling of the same PEP 503 name takes precedence over a bad version.
            if let previous = first[package.key] {
                let conflict = "规范名称冲突，环境中有多个同名分发包。"
                reasons[previous] = conflict
                reasons[index] = conflict
                continue
            }
            first[package.key] = index
            guard syntax.validVersion(package.version) else {
                reasons[index] = "版本未知、格式未支持或超过 256 字节。"
                continue
            }
            bytes += package.name.utf8.count + package.version.utf8.count + 3 // == and LF
        }

        if !reasons.isEmpty {
            let issues = try packages.indices.compactMap { index -> IssueRow? in
                try Task.checkCancellation()
                return reasons[index].map { IssueRow(id: index + 1, reason: $0) }
            }
            return Pins(environmentID: snapshot.environmentID, snapshotID: snapshot.id,
                        total: packages.count, lines: [], issues: issues, text: nil)
        }

        guard bytes <= byteLimit else { throw Limit.generatedBytes }
        let sorted = try packages.sorted { left, right in
            try Task.checkCancellation()
            return left.key < right.key
        }
        var lines: [String] = []
        lines.reserveCapacity(packages.count)
        var text = ""
        text.reserveCapacity(bytes)
        for package in sorted {
            try Task.checkCancellation()
            let line = "\(package.name)==\(package.version)"
            lines.append(line)
            text += line
            text += "\n"
        }
        try Task.checkCancellation()
        return Pins(environmentID: snapshot.environmentID, snapshotID: snapshot.id,
                    total: packages.count, lines: lines, issues: [], text: text.isEmpty ? nil : text)
    }
}
