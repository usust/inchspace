import Foundation

nonisolated struct HostEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    var address: String
    var hostnames: [String]
    var comment: String
    var enabled: Bool
    var isSystem: Bool
    var lineIndex: Int

    var hostnameText: String { hostnames.joined(separator: " ") }
}

nonisolated struct HostsLine: Identifiable, Hashable, Sendable {
    let id: UUID
    var raw: String
    var entry: HostEntry?
}

nonisolated struct HostsDocument: Sendable {
    var lines: [HostsLine]
    var endsWithNewline: Bool

    var entries: [HostEntry] { lines.compactMap(\.entry) }
    var rendered: String { lines.map(\.raw).joined(separator: "\n") + (endsWithNewline ? "\n" : "") }
}

nonisolated struct HostsImportPreview {
    enum Category: String, CaseIterable {
        case added = "新增", conflict = "同名冲突", duplicate = "重复", system = "系统记录"
    }

    struct Row: Identifiable {
        let entry: HostEntry
        let category: Category
        let conflicts: [String]
        var id: UUID { entry.id }
    }

    let rows: [Row]

    init(_ incoming: [HostEntry], document: HostsDocument) {
        struct Mapping: Hashable { let address: String; let enabled: Bool }
        var seen = [String: Set<Mapping>]()
        var firstMapping = [String: Mapping]()
        func index(_ entry: HostEntry) {
            let mapping = Mapping(address: entry.address, enabled: entry.enabled)
            for name in entry.hostnames {
                let key = name.lowercased()
                if firstMapping[key] == nil { firstMapping[key] = mapping }
                seen[key, default: []].insert(mapping)
            }
        }
        for entry in document.entries { index(entry) }
        rows = incoming.map { entry in
            if entry.isSystem { return Row(entry: entry, category: .system, conflicts: []) }
            let mapping = Mapping(address: entry.address, enabled: entry.enabled)
            var duplicate = true
            var conflicts: [String] = []
            for name in entry.hostnames {
                let existing = seen[name.lowercased()] ?? []
                guard !existing.contains(mapping) else { continue }
                duplicate = false
                if let previous = firstMapping[name.lowercased()] {
                    conflicts.append("\(name) 已有 \(previous.address)\(previous.enabled ? "" : "（已停用）")")
                }
            }
            // An excluded conflict must never become importable by allowing duplicates alone.
            if conflicts.isEmpty { index(entry) }
            return Row(entry: entry, category: duplicate ? .duplicate : conflicts.isEmpty ? .added : .conflict,
                       conflicts: conflicts)
        }
    }

    func selected(includingConflicts: Bool, includingDuplicates: Bool) -> [HostEntry] {
        rows.compactMap { row in
            switch row.category {
            case .added: row.entry
            case .conflict: includingConflicts ? row.entry : nil
            case .duplicate: includingDuplicates ? row.entry : nil
            case .system: nil
            }
        }
    }
}

enum HostsFilter: String, CaseIterable, Identifiable {
    case all, enabled, disabled
    var id: String { rawValue }
    var title: String { switch self { case .all: "全部"; case .enabled: "启用"; case .disabled: "停用" } }
}

nonisolated struct HostsRestorePreview: Sendable {
    enum Change: String, Sendable { case added = "新增", removed = "移除", changed = "地址变化", toggled = "启停变化" }
    struct Mapping: Equatable, Sendable {
        let address: String
        let enabled: Bool
        var label: String { address + (enabled ? "" : "（停用）") }
    }
    struct Row: Identifiable, Sendable {
        let id: String
        let before: [Mapping]
        let after: [Mapping]
        var change: Change {
            if before.isEmpty { return .added }
            if after.isEmpty { return .removed }
            return before.map(\.address) == after.map(\.address) ? .toggled : .changed
        }
        var detail: String {
            [before, after].filter { !$0.isEmpty }.map { $0.map(\.label).joined(separator: "、") }.joined(separator: " → ")
        }
    }
    let backup: URL
    let current: String
    let replacement: String
    let rows: [Row]
    let altersSystem: Bool
    var hasChanges: Bool { !current.utf8.elementsEqual(replacement.utf8) }
    var summary: String {
        guard hasChanges else { return "备份与当前 Hosts 完全一致。" }
        if rows.isEmpty { return "映射一致，文件文本或排列有变化。" }
        return [Change.added, .removed, .changed, .toggled].map { change in
            "\(change.rawValue) \(rows.filter { $0.change == change }.count)"
        }.joined(separator: " · ")
    }

    init(backup: URL, current: HostsDocument, replacement: HostsDocument) {
        func index(_ document: HostsDocument) -> [String: [Mapping]] {
            var result = [String: [Mapping]]()
            for entry in document.entries {
                for name in entry.hostnames { result[name.lowercased(), default: []].append(Mapping(address: entry.address, enabled: entry.enabled)) }
            }
            return result
        }
        self.backup = backup
        self.current = current.rendered
        self.replacement = replacement.rendered
        let old = index(current), new = index(replacement)
        rows = Set(old.keys).union(new.keys).sorted().compactMap { name in
            old[name] == new[name] ? nil : Row(id: name, before: old[name] ?? [], after: new[name] ?? [])
        }
        let systemNames = Set((current.entries + replacement.entries).filter(\.isSystem).flatMap(\.hostnames).map { $0.lowercased() })
        altersSystem = rows.contains { systemNames.contains($0.id) }
    }

    func verify(current: String, backup: String) throws {
        guard self.current.utf8.elementsEqual(current.utf8) else { throw HostsError.changedOnDisk }
        guard replacement.utf8.elementsEqual(backup.utf8), hasChanges else { throw HostsError.backupChanged }
    }
}

enum HostsError: LocalizedError {
    case invalidLine(Int), changedOnDisk, backupChanged
    case invalidAddress, invalidHostname(String), protectedSystemEntry, entryNotFound
    case fileTooLarge, invalidContent, authorizationCancelled, writeFailed(String), backupNotFound

    var errorDescription: String? {
        switch self {
        case .invalidLine(let number): "第 \(number) 行不是有效的 Hosts 映射。"
        case .changedOnDisk: "Hosts 在其他位置被修改，请刷新后重试。"
        case .backupChanged: "所选备份已变化，请重新预览。"
        case .invalidAddress: "请输入有效的 IPv4 或 IPv6 地址。"
        case .invalidHostname(let name): "Hostname“\(name)”格式无效。"
        case .protectedSystemEntry: "这是 macOS 系统 Hosts 项，不能编辑、删除或停用。"
        case .entryNotFound: "该 Hosts 项已不存在，请刷新后重试。"
        case .fileTooLarge: "Hosts 文件异常过大，已停止写入。"
        case .invalidContent: "Hosts 内容未通过安全校验。"
        case .authorizationCancelled: "已取消管理员授权。"
        case .writeFailed(let message): "无法保存 /etc/hosts：\(message)"
        case .backupNotFound: "所选备份不存在。"
        }
    }
}
