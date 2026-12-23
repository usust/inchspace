import Foundation

@MainActor
extension ProjectResourceUsage.Snapshot {
    init(projects: [WorkspaceProject], launchpad: LaunchpadRepository, runner: RunnerStore,
         sync: FileSyncStore, servers: ServerManager, python: PythonEnvironmentStore, chat: AIChatStore) {
        var references: [ProjectReference.Kind: Set<UUID>] = [:]
        for project in projects {
            for ref in project.resources { references[ref.kind, default: []].insert(ref.objectID) }
        }

        var labels: [ProjectResourceUsage.Label] = []
        var unknown: Set<ProjectReference.Kind> = []

        // Defer each store read until its kind is needed. Keep repeated IDs for ambiguity checks.
        func collect<T: Identifiable>(_ kind: ProjectReference.Kind, _ source: @autoclosure () -> [T]?,
                                      relocate: (T) -> Bool = { _ in false }, title: (T) -> String?) where T.ID == UUID {
            guard let ids = references[kind] else { return }
            guard let items = source() else { unknown.insert(kind); return }
            for item in items where ids.contains(item.id) {
                guard let name = title(item) else { continue }
                labels.append(.init(id: .init(kind: kind, objectID: item.id), title: name, relocate: relocate(item)))
            }
        }

        collect(.shortcut, (try? launchpad.configurationSnapshot())?.items, relocate: { !$0.isAvailable }) {
            // Website titles may come directly from the host or page, with no provenance flag.
            $0.category == .website ? "网站收藏" : $0.name
        }
        collect(.task, runner.loadError == nil ? runner.tasks : nil, title: \.name)
        collect(.sync, sync.loadFailed ? nil : sync.tasks, title: \.name)
        collect(.server, servers.loadFailed ? nil : servers.servers, title: \.name)
        collect(.python, python.loadFailed ? nil : python.environments, title: \.name)
        collect(.conversation, chat.starting || chat.startError != nil || chat.selected == nil ? nil : chat.sessions) {
            guard !$0.info.isBlank else { return nil }
            // The automatic title contains the start of the first question.
            return $0.info.isRenamed ? $0.info.title : "AI 对话"
        }
        self.init(projects: projects, labels: labels, unknown: unknown)
    }
}
