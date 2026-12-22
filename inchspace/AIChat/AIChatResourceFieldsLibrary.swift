import Foundation

extension AIChatResourceFields {
    static func runnerFields(_ store: RunnerStore) -> [AIConfigField] {
        let groups = Records<RunnerTaskGroup>(list: {
            guard store.loadError == nil else { throw AIChatToolError.unavailable }
            return store.taskGroups
        }, name: \.name, detail: { group in
            "运行中心 · \(store.tasks.filter { $0.groupID == group.id }.count) 个任务"
        }, revision: { group in
            try fingerprint(group) + fingerprint(store.tasks.filter { $0.groupID == group.id }.map(\.id))
        })
        let tasks = Records<RunnerTask>(list: {
            guard store.loadError == nil else { throw AIChatToolError.unavailable }
            return store.tasks
        }, name: \.name, detail: { task in
            let group = store.taskGroups.first { $0.id == task.groupID }?.name ?? RunnerTaskGroup.ungroupedName
            return "\(group) · \(task.launchMode.title)"
        }, revision: { task in
            try fingerprint(task) + fingerprint(store.taskGroups) + fingerprint(store.history.retaining.contains(task.id))
        })
        func save(_ task: RunnerTask) throws {
            try store.saveTaskMetadata(id: task.id, name: task.name, favorite: task.isFavorite,
                                       groupID: task.groupID, port: task.port)
        }
        return [
            tasks.rename("runner.name", "运行中心任务名称") { task, name in
                var draft = task
                draft.name = name
                try save(draft)
            },
            tasks.field("runner.favorite", "运行中心任务收藏", .bool, reset: .bool(false), read: { .bool($0.isFavorite) }) { task, value in
                var draft = task
                draft.isFavorite = value == .bool(true)
                try save(draft)
            },
            tasks.field("runner.launchMode", "运行中心任务运行方式（临时或后台，登录自动启动请用原编辑器）",
                        .choice([RunnerLaunchMode.temporary.rawValue, RunnerLaunchMode.background.rawValue]),
                        reset: .string(RunnerLaunchMode.temporary.rawValue),
                        risk: "下次启动任务时生效。后台任务在退出应用后可能继续运行。现有进程不会重启。",
                        read: { .string($0.launchMode.rawValue) }) { task, value in
                guard case .string(let raw) = value, let mode = RunnerLaunchMode(rawValue: raw), mode != .login
                else { throw AIChatToolError.invalidCall }
                var draft = task
                draft.launchMode = mode
                try store.saveTask(draft, editing: true)
            },
            tasks.field("runner.retainOutput", "运行中心任务历史保留部分输出", .bool, reset: .bool(false),
                        risk: "开启后从下次运行起在本机保留最后 100 行、最多 16 KiB 输出，可能包含敏感信息。关闭会删除已保留的输出。",
                        read: { task in
                guard !store.historyUnreadable else { throw AIChatToolError.unavailable }
                return .bool(store.history.retaining.contains(task.id))
            }) { task, value in
                guard !store.historyUnreadable else { throw AIChatToolError.unavailable }
                let enabled = value == .bool(true)
                store.retainOutput(enabled, for: task.id)
                guard store.history.retaining.contains(task.id) == enabled else { throw AIChatToolError.executionFailed }
            },
            tasks.field("runner.group", "任务所属已有分组或未分组", .text(128), reset: .string(RunnerTaskGroup.ungroupedName),
                        privateValue: true, validate: { value in
                guard case .string(let name) = value else { throw AIChatToolError.invalidCall }
                if name != RunnerTaskGroup.ungroupedName { _ = try groups.unique(named: name) }
            }, read: { task in
                guard let groupID = task.groupID else { return .string(RunnerTaskGroup.ungroupedName) }
                return .string(try groups.current(groupID).name)
            }) { task, value in
                guard case .string(let name) = value else { throw AIChatToolError.invalidCall }
                var draft = task
                draft.groupID = name == RunnerTaskGroup.ungroupedName ? nil : try groups.unique(named: name).id
                try save(draft)
            },
            tasks.field("runner.port", "任务网页端口，0 清除，仅限未设置完整网址的任务", .int(0...65535), reset: .int(0),
                        read: { task in
                guard task.webURL == nil else { throw AIChatToolError.unavailable }
                return .int(task.port ?? 0)
            }) { task, value in
                guard case .int(let port) = value, task.webURL == nil else { throw AIChatToolError.unavailable }
                var draft = task
                draft.port = port == 0 ? nil : port
                try save(draft)
            },
            groups.rename("runnerGroup.name", "运行中心分组名称") { group, name in
                var draft = RunnerGroupDraft(group: group, tasks: store.tasks)
                draft.name = name
                try store.saveGroup(draft)
            },
            groups.existence("runnerGroup.exists", "运行中心分组", create: { name in
                try store.saveGroup(RunnerGroupDraft(name: name))
                return try groups.unique(named: name).id
            }, remove: { try store.removeEmptyGroup($0.id) })
        ]
    }

    static func projectFields(_ store: ProjectStore) -> [AIConfigField] {
        let records = Records<WorkspaceProject>(list: {
            guard !store.loadFailed else { throw AIChatToolError.unavailable }
            return store.projects
        }, name: \.name, detail: { "项目 · \($0.resources.count) 项关联资源 · \($0.startup.count) 个启动项" })
        func save(_ project: WorkspaceProject) throws {
            let selected = store.selectedID
            try store.save(project)
            store.selectedID = selected
        }
        return [
            records.rename("project.name", "工作区项目名称") { project, name in
                var draft = project
                draft.name = name
                try save(draft)
            },
            records.field("project.pinned", "工作区项目置顶", .bool, reset: .bool(false), read: { .bool($0.pinned) }) { project, value in
                var draft = project
                draft.pinned = value == .bool(true)
                try save(draft)
            },
            records.existence("project.exists", "工作区项目", create: { name in
                let project = WorkspaceProject(name: name)
                try store.save(project)
                return project.id
            }, remove: { project in
                guard project.resources.isEmpty, project.startup.isEmpty else { throw AIChatToolError.unavailable }
                try store.remove(project.id)
            })
        ]
    }

    static func pythonFields(_ store: PythonEnvironmentStore) -> [AIConfigField] {
        let records = Records<PythonEnvironment>(list: {
            guard !store.loadFailed else { throw AIChatToolError.unavailable }
            return store.environments
        }, name: \.name, detail: { "Python 环境 · \($0.terminalTarget.title)" })
        return [
            records.rename("python.name", "Python 环境名称") { environment, name in
                var draft = environment
                draft.name = name
                try store.save(draft)
            },
            records.field("python.terminalTarget", "Python 环境的默认终端", .choice(PythonTerminalTarget.allCases.map(\.rawValue)),
                          reset: .string(PythonTerminalTarget.builtIn.rawValue), read: { .string($0.terminalTarget.rawValue) }) { environment, value in
                guard case .string(let raw) = value, let target = PythonTerminalTarget(rawValue: raw) else { throw AIChatToolError.invalidCall }
                var draft = environment
                draft.terminalTarget = target
                try store.save(draft)
            }
        ]
    }

    static func launchpadFields(_ repository: LaunchpadRepository) -> [AIConfigField] {
        func snapshot() throws -> LaunchpadLibrary {
            guard let library = try? repository.configurationSnapshot() else { throw AIChatToolError.unavailable }
            return library
        }
        let items = Records<LaunchItem>(list: { try snapshot().items }, name: \.name,
                                        detail: { "启动台 · \($0.category.title) · 第 \($0.pageIndex + 1) 页" })
        let groups = Records<LaunchGroup>(list: { try snapshot().groups }, name: \.name,
                                          detail: { "启动台文件夹 · \($0.itemIDs.count) 项收藏" })
        return [
            items.rename("launchpad.name", "启动台收藏名称") { item, name in
                try repository.saveEdit { repository.renameItem(id: item.id, to: name) }
            },
            groups.rename("launchpadGroup.name", "启动台文件夹名称") { group, name in
                try repository.saveEdit { repository.renameGroup(id: group.id, to: name) }
            }
        ]
    }
}
