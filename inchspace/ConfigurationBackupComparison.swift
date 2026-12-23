import CryptoKit
import Foundation

/// A read-only comparison of two validated, portable configuration snapshots.
nonisolated enum ConfigurationBackupComparison {
    typealias Section = ConfigurationBackup.Section

    enum Filter: String, CaseIterable, Sendable {
        case all = "全部差异", onlyA = "仅 A", onlyB = "仅 B", changed = "不同"
    }

    struct Snapshot: Sendable {
        let exportedAt: Date
        let appVersion: String
        let sections: Set<Section>
        fileprivate let entries: [Key: Entry]
        fileprivate let settings: [Section: [(String, String)]]

        init(_ document: ConfigurationBackup) {
            exportedAt = document.exportedAt
            appVersion = Self.version(document.appVersion)
            sections = document.sections
            var entries: [Key: Entry] = [:]
            var settings: [Section: [(String, String)]] = [:]
            // The non-optional library and preferences accessors supply defaults for missing sections.
            if sections.contains(.library) {
                let library = document.library
                entries.reserveCapacity(library.items.count + library.groups.count)
                for item in library.items {
                    let key = Key(id: item.id, isGroup: false)
                    let target: Target
                    switch item.target {
                    case let .application(identifier, path): target = .application(digest(identifier), path.map(digest))
                    case let .directory(path): target = .directory(digest(path))
                    case let .website(url): target = .website(digest(url))
                    }
                    entries[key] = Entry(name: item.name, category: item.category.title, page: item.pageIndex,
                                         position: item.orderIndex, target: target, icon: item.iconReference.map(digest),
                                         group: item.groupID)
                }
                for group in library.groups {
                    let key = Key(id: group.id, isGroup: true)
                    entries[key] = Entry(name: group.name, category: group.category.title, page: group.pageIndex,
                                         position: group.orderIndex, members: group.itemIDs)
                }
                settings[.library] = [("启动台网格", "\(library.layout.rows) 行 × \(library.layout.columns) 列")]
            }
            if sections.contains(.preferences) {
                let preferences = document.preferences
                settings[.preferences] = [
                    ("打开后隐藏窗口", preferences.hidesAfterOpen ? "开启" : "关闭"),
                    ("窗口位置", preferences.windowPosition.title)
                ]
            }
            if let layout = document.layout {
                let pins = PinnedTools(rawValue: layout.pinnedTools).destinations
                let modules = OverviewModules(rawValue: layout.overviewModules)
                let hidden = OverviewModule.allCases.filter(modules.hidden.contains)
                settings[.layout] = [
                    ("收藏工具及顺序", pins.isEmpty ? "无" : pins.map(\.title).joined(separator: " → ")),
                    ("总览模块顺序", modules.order.map(\.title).joined(separator: " → ")),
                    ("隐藏的总览模块", hidden.isEmpty ? "无" : hidden.map(\.title).joined(separator: "、")),
                    ("总览工具列表", layout.showsFavorites ? "收藏" : "最近使用")
                ]
            }
            if let tools = document.tools {
                settings[.tools] = [
                    ("归档浏览模式", tools.archiveLayout == ArchiveBrowserLayout.list.rawValue ? "列表" : "图标"),
                    ("桌宠大小", PetSize(rawValue: tools.petSize)?.title ?? "未知"),
                    ("桌宠气泡时长", "\(tools.bubbleSeconds) 秒"),
                    ("AI 对话侧栏", tools.chatSidebarVisible ? "显示" : "隐藏")
                ]
            }
            self.entries = entries
            self.settings = settings
        }

        private static func version(_ value: String) -> String {
            guard (1...24).contains(value.utf8.count) else { return "未知" }
            let parts = value.utf8.split(separator: 46, omittingEmptySubsequences: false)
            guard parts.count <= 3,
                  parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { (48...57).contains($0) } }) else { return "未知" }
            return value
        }
    }

    /// Only the snapshot needs the private comparison keys. The report contains display values only.
    fileprivate struct Key: Hashable, Sendable {
        let id: UUID
        let isGroup: Bool
    }

    private static func digest(_ value: String) -> SHA256.Digest { SHA256.hash(data: Data(value.utf8)) }

    fileprivate enum Target: Equatable, Sendable {
        case application(SHA256.Digest, SHA256.Digest?)
        case directory(SHA256.Digest)
        case website(SHA256.Digest)
    }

    fileprivate struct Entry: Sendable {
        let label: String
        let name: SHA256.Digest
        let category: String
        let page: Int
        let position: Int
        let target: Target?
        let icon: SHA256.Digest?
        let group: UUID?
        let members: [UUID]

        init(name: String, category: String, page: Int, position: Int, target: Target? = nil,
             icon: SHA256.Digest? = nil, group: UUID? = nil, members: [UUID] = []) {
            self.name = digest(name)
            let display = Self.displayName(name)
            if case let .application(identifier, _) = target,
               identifier == self.name || identifier == digest(display) {
                label = "名称已隐藏"
            } else {
                label = display
            }
            self.category = category
            self.page = page
            self.position = position
            self.target = target
            self.icon = icon
            self.group = group
            self.members = members
        }

        // A user-supplied name can itself be a URL, file path or control sequence.
        // Omit the entire value in that case, including from the search index.
        private static func displayName(_ value: String) -> String {
            guard value.utf8.count <= 192, value.unicodeScalars.count <= 48,
                  value.unicodeScalars.allSatisfy({ scalar in
                      if scalar.properties.isDefaultIgnorableCodePoint { return false }
                      switch scalar.properties.generalCategory {
                      case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter, .decimalNumber: return true
                      default: return " _-+·()（）".unicodeScalars.contains(scalar)
                      }
                  }) else { return "名称已隐藏" }
            let name = value.trimmingCharacters(in: .whitespaces)
            guard UUID(uuidString: name) == nil else { return "名称已隐藏" }
            return name.isEmpty ? "未命名" : name
        }

        func differences(from other: Self) -> [String] {
            var result: [String] = []
            if name != other.name { result.append("名称") }
            if category != other.category { result.append("类别") }
            if target != other.target { result.append("目标") }
            if icon != other.icon { result.append("图标来源") }
            if page != other.page || position != other.position { result.append("保存位置") }
            if group != other.group { result.append("所属分组") }
            if members != other.members {
                result.append(Set(members) == Set(other.members) ? "成员顺序" : "分组成员")
            }
            return result
        }
    }

    struct Row: Identifiable, Sendable {
        let id: Int
        let section: Section
        let kind: Filter
        let title: String
        let fields: [String]
        let a: String?
        let b: String?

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
        let shared: [Section]
        let onlyA: [Section]
        let onlyB: [Section]
        fileprivate let rows: [Row]
        fileprivate let counts: [Section: [Filter: Int]]

        func count(_ filter: Filter = .all, section: Section? = nil) -> Int {
            if let section { return counts[section]?[filter] ?? 0 }
            return shared.reduce(0) { $0 + (counts[$1]?[filter] ?? 0) }
        }

        @concurrent func page(_ number: Int, section: Section?, filter: Filter, query: String) async throws -> Page {
            try Task.checkCancellation()
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var matches: [Int] = []
            for index in rows.indices {
                try Task.checkCancellation()
                let row = rows[index]
                guard section == nil || row.section == section, filter == .all || row.kind == filter,
                      term.isEmpty || row.search.contains(term) else { continue }
                matches.append(index)
            }
            let pages = max(1, (matches.count + Page.size - 1) / Page.size)
            let index = min(max(number, 0), pages - 1)
            let visible = matches.dropFirst(index * Page.size).prefix(Page.size).map { rows[$0] }
            try Task.checkCancellation()
            return Page(rows: visible, index: index, pages: pages, count: matches.count)
        }
    }

    @concurrent static func compare(_ a: Snapshot, _ b: Snapshot) async throws -> Report {
        try Task.checkCancellation()
        let shared = Section.allCases.filter(a.sections.intersection(b.sections).contains)
        let onlyA = Section.allCases.filter(a.sections.subtracting(b.sections).contains)
        let onlyB = Section.allCases.filter(b.sections.subtracting(a.sections).contains)
        var rows: [Row] = []
        var counts: [Section: [Filter: Int]] = [:]
        func append(_ section: Section, _ title: String, _ left: String?, _ right: String?, fields: [String] = []) {
            let kind: Filter = left == nil ? .onlyB : right == nil ? .onlyA : .changed
            // Index only the safe visible text, once per report rather than once per keystroke.
            let labels = [section.title, kind.rawValue, title, left ?? "", right ?? ""] + fields
            rows.append(Row(id: rows.count + 1, section: section, kind: kind, title: title, fields: fields,
                            a: left, b: right, search: labels.joined(separator: "\n").lowercased()))
            counts[section, default: [:]][kind, default: 0] += 1
            counts[section, default: [:]][.all, default: 0] += 1
        }
        if shared.contains(.library) {
            // Sort by saved position, never by untrusted names or dictionary iteration order.
            // Number differing entries before filtering so same-name rows remain distinguishable.
            let entries = try a.entries.merging(b.entries, uniquingKeysWith: { first, _ in first }).sorted { x, y in
                try Task.checkCancellation()
                if x.value.category != y.value.category { return x.value.category < y.value.category }
                if x.value.page != y.value.page { return x.value.page < y.value.page }
                if x.value.position != y.value.position { return x.value.position < y.value.position }
                if x.key.isGroup != y.key.isGroup { return x.key.isGroup }
                return x.key.id < y.key.id
            }
            for (key, entry) in entries {
                try Task.checkCancellation()
                let left = a.entries[key], right = b.entries[key]
                var fields: [String] = []
                var category = entry.category
                if let left, let right {
                    fields = left.differences(from: right)
                    if fields.isEmpty { continue }
                    if left.category != right.category { category = "\(left.category) → \(right.category)" }
                }
                let kind = key.isGroup ? "分组" : "入口"
                append(.library, "\(category) · \(kind) #\(rows.count + 1)", left?.label, right?.label, fields: fields)
            }
        }
        for section in shared {
            let values = Dictionary(uniqueKeysWithValues: b.settings[section] ?? [])
            for (title, left) in a.settings[section] ?? [] {
                if let right = values[title], left != right { append(section, title, left, right) }
            }
        }
        try Task.checkCancellation()
        return Report(shared: shared, onlyA: onlyA, onlyB: onlyB, rows: rows, counts: counts)
    }
}
