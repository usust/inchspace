import Foundation

extension AIChatResourceFields {
    /// Existing saved objects only. A name can resolve to one local ID or fail,
    /// never to the first similarly named record. Do not expose the catalog.
    struct Names {
        let catalog: () throws -> [(UUID, String)]

        func ids(_ value: AIConfigValue) throws -> [UUID] {
            guard case .string(let text) = value, AIConfigKind.text(1024).accepts(value) else { throw AIChatToolError.invalidCall }
            if text.isEmpty { return [] }
            let saved = try catalog()
            guard Set(saved.map(\.0)).count == saved.count else { throw AIChatToolError.unavailable }
            var ids: [UUID] = []
            for name in text.components(separatedBy: ",") {
                try validName(name)
                let matches = saved.filter { $0.1 == name }
                guard matches.count == 1, let id = matches.first?.0, !ids.contains(id) else { throw AIChatToolError.staleTarget }
                ids.append(id)
            }
            return ids
        }

        func value(_ selection: [UUID]) throws -> AIConfigValue {
            let saved = try catalog()
            let labels = selection.compactMap { id in saved.first(where: { $0.0 == id })?.1 }
            let value = AIConfigValue.string(labels.joined(separator: ","))
            guard try ids(value) == selection else { throw AIChatToolError.unavailable }
            return value
        }

        func version() throws -> String {
            try fingerprint(catalog().map { [$0.0.uuidString, $0.1] })
        }
    }

    static func projectLinks(_ store: ProjectStore, runner: RunnerStore, servers: ServerManager,
                             python: PythonEnvironmentStore, sync: FileSyncStore, repository: LaunchpadRepository) -> [AIConfigField] {
        func links(_ key: String, _ title: String, _ kind: ProjectReference.Kind, startup: Bool = false,
                   catalog: @escaping () throws -> [(UUID, String)]) -> AIConfigField {
            let names = Names(catalog: catalog)
            let records = Records<WorkspaceProject>(list: {
                guard !store.loadFailed else { throw AIChatToolError.unavailable }
                return store.projects
            }, name: \.name, detail: { project in
                "项目 · 已关联 \(project.resources.filter { $0.kind == kind }.count) 项\(title)"
            }, revision: { try fingerprint($0) + names.version() })
            let label = startup ? "项目一起启动的已关联\(title)" : "项目关联的\(title)"
            let risk = startup ? "替换该类启动项。仅保存清单，之后在项目页核对并启动时才会执行。"
                               : "替换该类关联，未列出的关联将移除。保留启动项，不删除资源或启动任务。"
            return records.field(key, "\(label)完整名单，按原顺序用英文逗号分隔", .text(1024),
                                 reset: .string(""), risk: risk,
                                 privateValue: true, validate: { _ = try names.ids($0) }, read: { project in
                try names.value(project.resources.filter { $0.kind == kind && (!startup || project.startup.contains($0)) }.map(\.objectID))
            }) { project, value in
                var draft = project
                let ids = try names.ids(value)
                let kept = project.resources.filter { $0.kind == kind && ids.contains($0.objectID) }
                let removed = project.resources.filter { $0.kind == kind && !ids.contains($0.objectID) }
                // Preserve the interleaving of existing resources, especially
                // startup order. New links are appended and never auto-selected.
                guard Array(ids.prefix(kept.count)) == kept.map(\.objectID) else { throw AIChatToolError.unavailable }
                if startup {
                    guard ids.count == kept.count, kept.allSatisfy(\.launchable) else { throw AIChatToolError.unavailable }
                    draft.startup.subtract(removed)
                    draft.startup.formUnion(kept)
                } else {
                    guard !removed.contains(where: project.startup.contains) else { throw AIChatToolError.unavailable }
                    for ref in removed { draft.setLinked(false, ref) }
                    for id in ids.dropFirst(kept.count) { draft.setLinked(true, .init(kind: kind, objectID: id)) }
                }
                let selected = store.selectedID
                try store.save(draft)
                store.selectedID = selected
            }
        }
        func tasks() throws -> [(UUID, String)] {
            guard runner.loadError == nil else { throw AIChatToolError.unavailable }
            return runner.tasks.map { ($0.id, $0.name) }
        }
        func shortcuts() throws -> [(UUID, String)] {
            guard let saved = try? repository.configurationSnapshot() else { throw AIChatToolError.unavailable }
            return saved.items.filter(\.isAvailable).map { ($0.id, $0.name) }
        }
        return [
            links("project.tasks", "运行中心任务", .task, catalog: tasks),
            links("project.startupTasks", "运行中心任务", .task, startup: true, catalog: tasks),
            links("project.shortcuts", "启动台收藏", .shortcut, catalog: shortcuts),
            links("project.startupShortcuts", "启动台收藏", .shortcut, startup: true, catalog: shortcuts),
            links("project.servers", "服务器", .server) {
                guard !servers.loadFailed else { throw AIChatToolError.unavailable }
                return servers.servers.map { ($0.id, $0.name) }
            },
            links("project.sync", "同步任务", .sync) {
                guard !sync.loadFailed else { throw AIChatToolError.unavailable }
                return sync.tasks.map { ($0.id, $0.name) }
            },
            links("project.python", "Python 环境", .python) {
                guard !python.loadFailed else { throw AIChatToolError.unavailable }
                return python.environments.map { ($0.id, $0.name) }
            }
        ]
    }
}
