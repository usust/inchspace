import SwiftUI

/// Results carry display names, stable identifiers and minimal context for ambiguous titles.
struct WorkspaceEntry: Identifiable, Equatable {
    enum Target: Hashable, Codable {
        case tool(SidebarDestination)
        case toolboxMode(DeveloperToolbox.Mode)
        case server(UUID), task(UUID), sync(UUID), shortcut(UUID, LaunchItemCategory)
        case document(UUID), transfer(UUID), approval(UUID)
        case project(UUID), python(UUID), conversation(UUID)

        var page: SidebarDestination {
            switch self {
            case .tool(let tool): tool
            case .toolboxMode: .toolbox
            case .server: .servers
            case .task: .runner
            case .sync: .fileSync
            case .shortcut: .workspace
            case .document, .transfer: .remoteFiles
            case .approval, .conversation: .aiChat
            case .project: .projects
            case .python: .pythonEnvironments
            }
        }

        var kind: WorkspaceSearchKind {
            switch self {
            case .tool, .toolboxMode: .tool
            case .server: .server
            case .task: .task
            case .sync: .sync
            case .shortcut(_, let category):
                switch category {
                case .application: .app
                case .directory: .folder
                case .website: .website
                }
            case .approval, .conversation: .conversation
            case .project: .project
            case .python: .python
            case .document, .transfer: .all
            }
        }

        var canRemember: Bool {
            switch self {
            case .tool, .toolboxMode, .approval, .document, .transfer: false
            default: true
            }
        }
    }

    let id: Target
    let title: String
    var subtitle: String

    static func tool(_ tool: SidebarDestination) -> Self {
        Self(id: .tool(tool), title: tool.title, subtitle: tool.summary)
    }

    static let toolboxEntries = DeveloperToolbox.Mode.allCases.map { mode in
        Self(id: .toolboxMode(mode), title: mode.navigationTitle, subtitle: SidebarDestination.toolbox.title)
    }

    static func server(_ server: Server, group: String?) -> Self {
        Self(id: .server(server.id), title: server.name, subtitle: group.map { "服务器 · \($0)" } ?? "服务器")
    }

    static func command(_ task: RunnerTask, group: String?) -> Self {
        Self(id: .task(task.id), title: task.name, subtitle: group.map { "命令任务 · \($0)" } ?? "命令任务")
    }

    static func sync(_ task: FileSyncTask, server: String?) -> Self {
        Self(id: .sync(task.id), title: task.name, subtitle: server.map { "文件同步 · \($0)" } ?? "文件同步")
    }

    /// Only identical labels need a tie breaker. Keep private targets out of the overlay and VoiceOver.
    static func distinguished(_ entries: [Self]) -> [Self] {
        let keys = entries.map { "\($0.title)\u{1f}\($0.subtitle)".lowercased() }
        var counts: [String: Int] = [:]
        for key in keys { counts[key, default: 0] += 1 }
        var positions: [String: Int] = [:]
        return zip(entries, keys).map { entry, key in
            guard counts[key, default: 0] > 1 else { return entry }
            positions[key, default: 0] += 1
            var result = entry
            result.subtitle += " · 同名 \(positions[key, default: 0])/\(counts[key, default: 0])"
            return result
        }
    }
}

enum WorkspaceSearchKind: String, CaseIterable, Identifiable {
    case all = "全部类型", tool = "工具", project = "项目", server = "服务器", task = "命令任务", sync = "同步任务"
    case app = "应用", folder = "目录", website = "网站", python = "Python 环境", conversation = "AI 对话"
    var id: Self { self }
    static let shortcuts: [Self] = [.all, .app, .folder, .website]
    static let global = allCases.filter { $0 != .conversation }
}

/// Per-window bounded cache. Invalidation depends only on searchable labels, IDs, and recent order.
@MainActor final class WorkspaceSearchIndex {
    private struct Key: Hashable {
        let term: String
        let kind: WorkspaceSearchKind
        let from: SidebarDestination
    }
    private var catalog: [WorkspaceEntry] = []
    private var recent: [WorkspaceEntry.Target] = []
    private var cache: [Key: [WorkspaceEntry]] = [:]
    private var names: [(WorkspaceEntry, String, String)] = []

    func matches(_ query: String, entries: [WorkspaceEntry], kind: WorkspaceSearchKind = .all,
                 from: SidebarDestination = .overview, recent: [WorkspaceEntry.Target] = []) -> [WorkspaceEntry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !term.isEmpty else { return [] }
        if entries != catalog {
            catalog = entries
            names = WorkspaceEntry.distinguished(entries).map { ($0, $0.title.lowercased(), $0.subtitle.lowercased()) }
            cache.removeAll()
        }
        if self.recent != recent { self.recent = recent; cache.removeAll() }
        let key = Key(term: term, kind: kind, from: from)
        if let hit = cache[key] { return hit }
        let words = term.split(whereSeparator: \.isWhitespace).map(String.init)
        var hits: [(entry: WorkspaceEntry, score: Int)] = []
        for (entry, title, context) in names where kind == .all || kind == entry.id.kind {
            let score: Int
            if case .toolboxMode(let mode) = entry.id {
                guard let match = mode.searchScore(words: words) else { continue }
                score = match
            } else if title == term { score = entry.id.kind == .tool ? 600 : 400 }
            else if title.hasPrefix(term) { score = 300 }
            else if words.allSatisfy({ title.contains($0) }) { score = 200 }
            else if words.allSatisfy({ title.contains($0) || context.contains($0) }) { score = 100 }
            else if case .tool(let tool) = entry.id, tool.matches(term) { score = 90 }
            else { continue }
            let boost = recent.firstIndex(of: entry.id).map { max(0, 12 - $0) } ?? 0
            // A local title match may win over other resources, but never displace an exact tool name.
            let local = from == .workspace && entry.id.page == .workspace && entry.id.kind != .tool && score >= 300 ? 120 : 0
            hits.append((entry, score + local + boost))
        }
        if hits.contains(where: { if case .toolboxMode = $0.entry.id { true } else { false } }) {
            hits.removeAll { $0.entry.id == .tool(.toolbox) }
        }
        let result = hits.sorted { $0.score > $1.score }.map(\.entry)
        if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
        cache[key] = result
        return result
    }
}

extension LaunchpadLibrary {
    var searchCatalog: [WorkspaceEntry] {
        shortcutCatalog(for: items, includingAvailability: true)
    }

    func shortcutCatalog(for shortcuts: [LaunchItem], includingAvailability: Bool) -> [WorkspaceEntry] {
        let names = Dictionary(groups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let context = distinguishingContext
        return shortcuts.map { item in
            let group = item.groupID.flatMap { names[$0] }
            let subtitle = [item.category.sectionTitle, group, context[item.id], includingAvailability && !item.isAvailable ? "目标不可用" : nil]
                .compactMap { $0 }.joined(separator: " · ")
            return WorkspaceEntry(id: .shortcut(item.id, item.category), title: item.name, subtitle: subtitle)
        }
    }

    private var distinguishingContext: [UUID: String] {
        let grouped = Dictionary(grouping: items) { item in "\(item.category.rawValue)\u{1f}\(item.name.lowercased())" }
        var context: [UUID: String] = [:]
        for siblings in grouped.values where siblings.count > 1 {
            var parents: [UUID: [String]] = [:]
            for item in siblings {
                switch item.target {
                case .website(let value):
                    guard let address = URLComponents(string: value),
                          let scheme = address.scheme?.lowercased(), ["http", "https"].contains(scheme),
                          let host = address.url?.host(), !host.isEmpty else { continue }
                    context[item.id] = host.lowercased()
                case .directory(let path): parents[item.id] = Self.parentNames(path)
                case .application(_, let path): parents[item.id] = path.map { Self.parentNames($0) }
                }
            }
            // Count suffixes once per depth, without opening files or resolving symlinks.
            var remaining = Set(parents.keys)
            for depth in 0..<(parents.values.map(\.count).max() ?? 0) {
                let suffixes = parents.mapValues { $0.suffix(depth + 1).joined(separator: "/") }
                let counts = Dictionary(grouping: suffixes.values, by: { $0.lowercased() })
                for id in remaining {
                    guard let suffix = suffixes[id], counts[suffix.lowercased()]?.count == 1 else { continue }
                    if !suffix.isEmpty { context[id] = suffix }
                    remaining.remove(id)
                }
                if remaining.isEmpty { break }
            }
        }
        return context
    }

    private static func parentNames(_ path: String) -> [String] {
        var components = path.split(separator: "/").dropLast()
        if components.first == "Users" { components = components.dropFirst(2) }
        if components.first == "~" { components = components.dropFirst() }
        return components.map(String.init)
    }

    func searchEntries(matching words: [String]) -> [WorkspaceEntry] {
        WorkspaceSearchIndex().matches(words.joined(separator: " "), entries: searchCatalog, from: .workspace)
    }
}

@MainActor struct WorkspaceExtras {
    var entries: () -> [WorkspaceEntry]
    var isValid: (WorkspaceEntry.Target) -> Bool
    var review: (WorkspaceEntry.Target) -> Void
    var selectedProjectID: () -> UUID? = { nil }
}

/// Only typed identifiers are persisted. Resolve current titles on demand and skip removed resources.
struct WorkspaceRecentResources: RawRepresentable, Equatable {
    static let storageKey = "navigation.recentResources"
    private(set) var targets: [WorkspaceEntry.Target] = []
    init() {}
    init(defaults: UserDefaults) { self.init(rawValue: defaults.string(forKey: Self.storageKey) ?? "") }
    init(rawValue: String) {
        let decoded = try? JSONDecoder().decode([WorkspaceEntry.Target].self, from: Data(rawValue.utf8))
        for target in (decoded ?? []).reversed() { record(target) }
    }
    var rawValue: String { (try? JSONEncoder().encode(targets)).map { String(decoding: $0, as: UTF8.self) } ?? "[]" }
    mutating func record(_ target: WorkspaceEntry.Target) {
        guard target.canRemember else { return }
        targets.removeAll { $0 == target }
        targets.insert(target, at: 0)
        targets = Array(targets.prefix(12))
    }
    func entries(in sources: WorkspaceSources) -> [WorkspaceEntry] {
        guard !targets.isEmpty else { return [] }
        let entries = Dictionary(WorkspaceEntry.distinguished(sources.resources).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return targets.compactMap { entries[$0] }
    }
}

@MainActor
struct WorkspaceSources {
    let runner: RunnerStore
    let servers: ServerManager
    let sync: FileSyncStore
    let launchpad: LaunchpadRepository
    let remote: RemoteFileWorkspace
    var chat: AIChatStore? = nil
    var extras: WorkspaceExtras? = nil
    // The menu bar can retain a copy of these sources after the window closes.
    weak var toolbox: DeveloperToolbox? = nil

    var resources: [WorkspaceEntry] {
        let hosts = Dictionary(servers.servers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let groups = Dictionary(runner.taskGroups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var result = servers.servers.map { server in
            WorkspaceEntry.server(server, group: servers.group(for: server)?.name)
        }
        result += runner.tasks.map { task in
            WorkspaceEntry.command(task, group: task.groupID.flatMap { groups[$0] })
        }
        result += sync.tasks.map { task in
            WorkspaceEntry.sync(task, server: hosts[task.serverID])
        }
        result += launchpad.library.searchCatalog
        result += extras?.entries() ?? []
        return result
    }

    var searchCatalog: [WorkspaceEntry] {
        OverviewToolLibrary.toolEntries + (toolbox == nil ? [] : WorkspaceEntry.toolboxEntries) + resources
    }

    func search(_ query: String, from page: SidebarDestination) -> [WorkspaceEntry] {
        WorkspaceSearchIndex().matches(query, entries: searchCatalog, from: page)
    }

    func isValid(_ target: WorkspaceEntry.Target) -> Bool {
        switch target {
        case .tool: true
        case .toolboxMode: toolbox != nil
        case .server(let id): servers.servers.contains { $0.id == id }
        case .task(let id): runner.tasks.contains { $0.id == id }
        case .sync(let id): sync.tasks.contains { $0.id == id }
        case .shortcut(let id, let category): launchpad.item(withID: id)?.category == category
        case .document(let id): remote.tabs.contains { $0.editor.documents.contains { $0.id == id } }
        case .transfer(let id): remote.transfers.transfers.contains { $0.id == id }
        case .approval(let id): chat?.sessions.contains { $0.approval?.id == id } == true
        case .project, .python, .conversation: extras?.isValid(target) == true
        }
    }

    /// No search or notification action starts a process, accepts a prompt, or opens an external target.
    func route(to target: WorkspaceEntry.Target) -> WorkspaceRoute {
        // A mode switch stays on one page in Back/Forward history.
        let historyTarget: WorkspaceEntry.Target = target.page == .toolbox ? .tool(.toolbox) : target
        return WorkspaceRoute(destination: target.page, target: historyTarget, isStillValid: { isValid(target) }) {
            guard isValid(target) else { return }
            switch target {
            case .tool: break
            case .toolboxMode(let mode): toolbox?.mode = mode
            case .server(let id): servers.requestedServerReview = id
            case .task(let id): runner.requestedLogTaskID = id
            case .sync(let id): sync.requestedReview = .init(id: id, retry: false)
            case .shortcut(let id, _): launchpad.requestedReview = id
            case .document(let id):
                if let tab = remote.tabs.first(where: { $0.editor.documents.contains { $0.id == id } }) {
                    remote.select(tab)
                    tab.editor.selection = id
                }
            case .transfer(let id):
                if let row = remote.transfers.transfers.first(where: { $0.id == id }) {
                    if let tab = remote.owner(of: row) { remote.select(tab) }
                    remote.active.requestedTransferID = id
                }
            case .approval(let id):
                if let session = chat?.sessions.first(where: { $0.approval?.id == id }) { chat?.select(session) }
            case .project, .python, .conversation: extras?.review(target)
            }
        }
    }
}
