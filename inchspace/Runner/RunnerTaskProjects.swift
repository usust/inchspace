import Foundation

/// Project names and startup positions use the complete library, including
/// unrelated projects with the same name and unresolved startup references.
struct RunnerTaskProjects {
    struct Link: Identifiable, Equatable {
        let id: UUID
        let name: String
        let startupNumber: Int?

        var title: String {
            guard let startupNumber else { return name }
            return "\(name) · 启动项 \(startupNumber)"
        }

        func target(for taskID: UUID, store: RunnerStore, projects: ProjectStore?) -> WorkspaceEntry.Target? {
            guard store.tasks.contains(where: { $0.id == taskID }),
                  RunnerTaskProjects.current(for: taskID, projects: projects)?.contains(self) == true else { return nil }
            return .project(id)
        }
    }

    private var byTask: [UUID: [Link]] = [:]

    init(_ projects: [WorkspaceProject]) {
        let names = WorkspaceProject.displayNames(projects)
        for project in projects {
            let numbers = Dictionary(uniqueKeysWithValues: project.orderedStartup.enumerated().map { ($0.element, $0.offset + 1) })
            for ref in project.resources where ref.kind == .task {
                byTask[ref.objectID, default: []].append(Link(id: project.id, name: names[project.id] ?? project.name,
                                                             startupNumber: numbers[ref]))
            }
        }
    }

    subscript(taskID: UUID) -> [Link] { byTask[taskID] ?? [] }

    /// Recheck the live library before following a menu item or approving deletion.
    /// nil means the impact is unknown, whereas [] means the task is unlinked.
    static func current(for taskID: UUID, projects: ProjectStore?) -> [Link]? {
        guard let projects, !projects.loadFailed else { return nil }
        return Self(projects.projects)[taskID]
    }
}

struct RunnerTaskDeletionRequest: Equatable {
    private let task: RunnerTask
    private let name: String
    private let links: [RunnerTaskProjects.Link]?
    private let state: RunnerTaskState
    private let recordIDs: [UUID]
    private let retaining: Bool
    private let historyUnreadable: Bool

    init?(task: RunnerTask, store: RunnerStore, projects: ProjectStore?) {
        guard store.tasks.contains(task), let state = store.snapshots[task.id]?.state,
              !state.isActive, !store.isStopping(task.id) else { return nil }
        self.task = task
        self.state = state
        name = RunnerHistoryTaskNames(tasks: store.tasks, groups: store.taskGroups)[task.id] ?? task.name
        links = RunnerTaskProjects.current(for: task.id, projects: projects)
        recordIDs = store.history.runs(task.id).map(\.id)
        retaining = store.history.retaining.contains(task.id)
        historyUnreadable = store.historyUnreadable
    }

    var title: String { "删除“\(name)”？" }

    var message: String {
        let scope = historyUnreadable
            ? "将移除此任务的配置，保留工作目录及文件。运行历史无法读取，原历史文件会保留。"
            : "将移除此任务的配置、运行记录及保留的输出。工作目录及文件会保留。"
        guard let links else {
            return scope + "\n\n无法核对关联项目。若项目引用了此任务，删除后关联和相应启动项会失效。"
        }
        guard !links.isEmpty else { return scope }
        let startup = links.count { $0.startupNumber != nil }
        return scope + "\n\n此任务关联 \(links.count) 个项目，其中 \(startup) 个将它设为启动项。删除后，项目会保留失效的关联，需重新关联或移除。"
    }

    func confirm(store: RunnerStore, projects: ProjectStore?) {
        guard self == Self(task: task, store: store, projects: projects) else {
            store.presentedError = RunnerPresentedError(RunnerError.processFailed("任务、运行记录或项目关联已有变化，未删除任务。请重新核对后再确认。"))
            return
        }
        store.delete(task.id)
    }
}
