import Foundation

/// A review covers the complete requested set. Only the saved UUID references participate.
struct PythonEnvironmentImpact: Equatable {
    struct Row: Identifiable, Equatable {
        let id: UUID
        let name: String
        /// One-based position in the environment library, before searching or selecting.
        let position: Int
        let directProjects: [Link]
        let tasks: [Binding]
    }

    struct Binding: Identifiable, Equatable {
        let id: UUID
        let name: String
        let pathMismatch: Bool
        let projects: [Link]
    }

    struct Link: Identifiable, Equatable {
        let id: UUID
        let name: String
        /// Resource and startup positions count every entry, including unresolved references.
        let position: Int
        let startupNumber: Int?
    }

    let ids: Set<UUID>
    let rows: [Row]
    let tasksUnknown: Bool
    let projectsUnknown: Bool
    let blocksLaunch: Bool
    let canRemove: Bool
    var requiresAcknowledgement: Bool { tasksUnknown || projectsUnknown }

    /// Counts cover known links only. Direct and indirect sets may overlap.
    let taskCount: Int
    let directProjectCount: Int
    let indirectProjectCount: Int
    let projectCount: Int
    let startupProjectCount: Int

    // Retain the exact saved fields needed to detect edits without exposing them to the sheet.
    // A changed binding can still have the same mismatch badge or disambiguated name.
    private struct Registration: Equatable {
        let name: Data
        let path: Data
        let workingDirectory: Data
        let terminal: PythonTerminalTarget
    }

    private struct TaskSource: Equatable {
        let name: String
        let groupID: UUID?
        let groupName: String?
        let savedPath: Data?
    }

    private let registrations: [Registration]
    private let taskSources: [UUID: TaskSource]

    init?(ids: Set<UUID>, store: PythonEnvironmentStore, runner: RunnerStore?, projects: ProjectStore?) {
        self.init(ids: ids, environments: store.environments, environmentLoadFailed: store.loadFailed,
                  tasks: runner?.loadError == nil ? runner?.tasks : nil, groups: runner?.taskGroups ?? [],
                  projects: projects?.loadFailed == false ? projects?.projects : nil, launching: projects?.launching)
    }

    init?(ids: Set<UUID>, environments: [PythonEnvironment], environmentLoadFailed: Bool = false,
          tasks: [RunnerTask]?, groups: [RunnerTaskGroup] = [], projects: [WorkspaceProject]?, launching: UUID? = nil) {
        guard !ids.isEmpty else { return nil }
        let selected = environments.enumerated().filter { ids.contains($0.element.id) }
        guard selected.count == ids.count, Set(selected.map(\.element.id)) == ids else { return nil }
        self.ids = ids
        tasksUnknown = tasks == nil
        projectsUnknown = projects == nil
        let tasks = tasks ?? []
        let projects = projects ?? []

        let names = WorkspaceEntry.distinguished(environments.map {
            WorkspaceEntry(id: .python($0.id), title: $0.name, subtitle: "")
        })
        let taskNames = RunnerHistoryTaskNames(tasks: tasks, groups: groups)
        let groupNames = Dictionary(groups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let projectNames = WorkspaceProject.displayNames(projects)
        var byEnvironment: [UUID: [RunnerTask]] = [:]
        var sources: [UUID: TaskSource] = [:]
        for task in tasks {
            guard let id = task.pythonEnvironmentID, ids.contains(id) else { continue }
            guard sources[task.id] == nil else { return nil }
            sources[task.id] = TaskSource(name: task.name, groupID: task.groupID,
                                          groupName: task.groupID.flatMap { groupNames[$0] },
                                          savedPath: task.pythonEnvironmentPath.map { Data($0.utf8) })
            byEnvironment[id, default: []].append(task)
        }
        taskSources = sources
        taskCount = sources.count

        var links: [ProjectReference: [Link]] = [:]
        var direct = Set<UUID>(), indirect = Set<UUID>(), startup = Set<UUID>()
        for project in projects {
            var number = 0
            for (index, ref) in project.resources.enumerated() {
                let launchable = project.startup.contains(ref)
                if launchable { number += 1 }
                switch ref.kind {
                case .python where ids.contains(ref.objectID): direct.insert(project.id)
                case .task where sources[ref.objectID] != nil:
                    indirect.insert(project.id)
                    if launchable { startup.insert(project.id) }
                default: continue
                }
                links[ref, default: []].append(Link(id: project.id, name: projectNames[project.id] ?? project.name,
                                                   position: index + 1, startupNumber: launchable ? number : nil))
            }
        }
        directProjectCount = direct.count
        indirectProjectCount = indirect.count
        projectCount = direct.union(indirect).count
        startupProjectCount = startup.count
        if let launching {
            let current = projects.first { $0.id == launching }
            blocksLaunch = current == nil || startup.contains(launching)
                || (tasksUnknown && current?.startup.contains { $0.kind == .task } == true)
        } else { blocksLaunch = false }
        canRemove = !environmentLoadFailed && !blocksLaunch

        registrations = selected.map { _, environment in
            Registration(name: Data(environment.name.utf8), path: Data(environment.path.utf8),
                         workingDirectory: Data(environment.workingDirectory.utf8), terminal: environment.terminalTarget)
        }
        rows = selected.map { index, environment in
            let bindings = byEnvironment[environment.id, default: []].map { task in
                Binding(id: task.id, name: taskNames[task.id] ?? task.name,
                        pathMismatch: task.pythonEnvironmentPath.map { $0 != environment.path } ?? false,
                        projects: links[.init(kind: .task, objectID: task.id)] ?? [])
            }
            return Row(id: environment.id, name: names[index].title + names[index].subtitle, position: index + 1,
                       directProjects: links[.init(kind: .python, objectID: environment.id)] ?? [], tasks: bindings)
        }
    }

    func isCurrent(ids: Set<UUID>, store: PythonEnvironmentStore, runner: RunnerStore?, projects: ProjectStore?) -> Bool {
        self.ids == ids && self == Self(ids: ids, store: store, runner: runner, projects: projects)
    }

    /// Rebuild and commit synchronously on the main actor. No deferred batch retry can reuse approval.
    func remove(ids: Set<UUID>, store: PythonEnvironmentStore, runner: RunnerStore?, projects: ProjectStore?,
                acknowledgingUnknown: Bool = false) throws {
        guard isCurrent(ids: ids, store: store, runner: runner, projects: projects) else {
            throw PythonEnvironmentError.invalid("环境选择或关联已有变化，未移除登记。请重新核对。")
        }
        guard canRemove else {
            throw PythonEnvironmentError.invalid(blocksLaunch ? "项目正在启动，请在启动结束后重新核对。" : "环境登记无法读取，已禁止移除。")
        }
        guard !requiresAcknowledgement || acknowledgingUnknown else {
            throw PythonEnvironmentError.invalid("部分关联无法核对，请先确认可能受到的影响。")
        }
        try store.remove(ids: ids)
    }
}
