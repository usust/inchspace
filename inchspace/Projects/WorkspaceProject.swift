import AppKit
import SwiftUI
import Combine

/// References never contain paths, commands, environment values, chat text or bookmarks.
struct ProjectReference: nonisolated Hashable, Codable, Identifiable {
    enum Kind: String, CaseIterable, Codable {
        case shortcut, task, sync, server, python, conversation

        var page: SidebarDestination {
            switch self {
            case .shortcut: .workspace
            case .task: .runner
            case .sync: .fileSync
            case .server: .servers
            case .python: .pythonEnvironments
            case .conversation: .aiChat
            }
        }
    }
    let kind: Kind
    let objectID: UUID
    var id: Self { self }
    var launchable: Bool { kind == .shortcut || kind == .task }
}

struct WorkspaceProject: Identifiable, Codable, Equatable {
    var id = UUID()
    var name = ""
    var pinned = false
    var resources: [ProjectReference] = []
    var startup: Set<ProjectReference> = []
    // Local prerequisites run before the numbered shortcuts and commands.
    var dockerContainers: [String] = []

    var orderedStartup: [ProjectReference] { resources.filter(startup.contains) }
    var hasStartup: Bool { !startup.isEmpty || !dockerContainers.isEmpty }

    var resourceSummary: String {
        guard !dockerContainers.isEmpty else { return "\(resources.count) 项资源" }
        let containers = "\(dockerContainers.count) 个容器"
        return resources.isEmpty ? containers : "\(resources.count) 项资源 · " + containers
    }

    /// Reuse references (including ones that need repair) in their original order.
    /// The new project has its own identity, pin and launch choices.
    func templateDraft(among projects: [Self]) -> Self {
        let taken = Set(projects.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let base = "\(name.trimmingCharacters(in: .whitespacesAndNewlines)) 副本"
        var suggestion = base
        var suffix = 2
        while taken.contains(suggestion.lowercased()) {
            suggestion = "\(base) \(suffix)"
            suffix += 1
        }
        return Self(name: suggestion, resources: resources)
    }

    /// Launch order follows the resource list. Keep every non-startup resource in its original slot.
    mutating func moveStartup(_ reference: ProjectReference, by offset: Int) {
        guard offset == -1 || offset == 1 else { return }
        let slots = resources.indices.filter { startup.contains(resources[$0]) }
        guard let index = slots.firstIndex(where: { resources[$0] == reference }),
              slots.indices.contains(index + offset) else { return }
        resources.swapAt(slots[index], slots[index + offset])
    }

    static func displayNames(_ projects: [Self]) -> [UUID: String] {
        var result: [UUID: String] = [:]
        for siblings in Dictionary(grouping: projects, by: { $0.name.lowercased() }).values {
            for (index, project) in siblings.enumerated() {
                result[project.id] = siblings.count > 1 ? "\(project.name) · \(index + 1)/\(siblings.count)" : project.name
            }
        }
        return result
    }

    mutating func setLinked(_ linked: Bool, _ reference: ProjectReference) {
        if linked {
            if !resources.contains(reference) { resources.append(reference) }
        } else {
            resources.removeAll { $0 == reference }
            startup.remove(reference)
        }
    }

    mutating func replace(_ old: ProjectReference, with new: ProjectReference) {
        guard let index = resources.firstIndex(of: old), old.kind == new.kind,
              !resources.contains(new) else { return }
        resources[index] = new
        // New targets need independent consent to participate in batch launch.
        startup.remove(old)
    }

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        Set(dockerContainers).count == dockerContainers.count && dockerContainers.allSatisfy(ProjectDockerContainer.isValidName) &&
        Set(resources).count == resources.count && startup.isSubset(of: resources) && startup.allSatisfy(\.launchable)
    }
}

extension WorkspaceProject {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        pinned = try fields.decode(Bool.self, forKey: .pinned)
        resources = try fields.decode([ProjectReference].self, forKey: .resources)
        startup = try fields.decode(Set<ProjectReference>.self, forKey: .startup)
        dockerContainers = try fields.decodeIfPresent([String].self, forKey: .dockerContainers) ?? []
    }
}

struct ProjectNotice: Equatable {
    let text: String
    let severity: AppSeverity
}

@MainActor
final class ProjectStore: ObservableObject {
    @Published private(set) var projects: [WorkspaceProject] = []
    @Published private(set) var loadFailed = false
    @Published var selectedID: UUID?
    @Published private(set) var feedback: ProjectNotice?
    @Published private(set) var launching: UUID?
    @Published private(set) var closing: UUID?
    @Published private(set) var launchProgress: String?
    @Published private(set) var stopping = false
    @Published private var terminating = false
    private let runner: RunnerStore?
    private let docker: ProjectDockerManager
    private let url: URL

    var notice: String? { feedback?.text }
    var noticeSeverity: AppSeverity { feedback?.severity ?? .info }
    var isBusy: Bool { launching != nil || closing != nil || terminating }
    var dockerClient: any ProjectDockerClient { docker.client }

    init(url: URL? = nil, runner: RunnerStore? = nil, dockerClient: any ProjectDockerClient = LocalProjectDockerClient(),
         readinessTimeout: Duration = .seconds(60)) {
        self.runner = runner
        docker = ProjectDockerManager(client: dockerClient, readinessTimeout: readinessTimeout)
        self.url = url ?? URL.applicationSupportDirectory.appending(path: "vip.lylab.inchspace/projects.json")
        guard FileManager.default.fileExists(atPath: self.url.path) else { return }
        do {
            let saved = try JSONDecoder().decode([WorkspaceProject].self, from: Data(contentsOf: self.url))
            guard Set(saved.map(\.id)).count == saved.count, saved.allSatisfy(\.isValid) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            projects = saved
            selectedID = saved.first(where: \.pinned)?.id ?? saved.first?.id
        } catch {
            loadFailed = true
            showNotice("项目无法读取，已保留原文件并停止写入。\(error.localizedDescription)", severity: .error)
        }
    }

    func showNotice(_ text: String, severity: AppSeverity) {
        feedback = ProjectNotice(text: text, severity: severity)
    }

    func clearNotice() {
        feedback = nil
    }

    func save(_ draft: WorkspaceProject) throws {
        var project = draft
        project.name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard project.isValid else { throw ProjectError.invalid }
        var next = projects
        if let index = next.firstIndex(where: { $0.id == project.id }) {
            let old = next[index]
            if (old.dockerContainers != project.dockerContainers || old.orderedStartup != project.orderedStartup),
               isRunning(project.id) { throw ProjectError.running }
            next[index] = project
        } else { next.append(project) }
        try persist(next)
        selectedID = project.id
    }

    func remove(_ id: UUID) throws {
        guard !isRunning(id) else { throw ProjectError.running }
        try persist(projects.filter { $0.id != id })
        if selectedID == id { selectedID = projects.first?.id }
    }

    private func persist(_ value: [WorkspaceProject]) throws {
        guard !loadFailed, !isBusy else { throw ProjectError.invalid }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PrivateFile.writeAtomically(JSONEncoder().encode(value), to: url)
        projects = value
        clearNotice()
    }

    func extras(python: PythonEnvironmentStore, chat: AIChatStore) -> WorkspaceExtras {
        WorkspaceExtras(entries: {
            let names = WorkspaceProject.displayNames(self.projects)
            let projectEntries = self.projects.map { project in
                let suffix = names[project.id].map { String($0.dropFirst(project.name.count)) } ?? ""
                return WorkspaceEntry(id: .project(project.id), title: project.name,
                                      subtitle: "项目\(suffix) · \(project.resourceSummary)")
            }
            let pythonEntries = python.environments.map {
                WorkspaceEntry(id: .python($0.id), title: $0.name, subtitle: "Python 环境")
            }
            return projectEntries + pythonEntries + self.linkedConversationEntries(chat: chat)
        }, isValid: { target in
            switch target {
            case .project(let id): self.projects.contains { $0.id == id }
            case .python(let id): python.environments.contains { $0.id == id }
            case .conversation(let id): chat.sessions.contains { $0.id == id }
            default: false
            }
        }, review: { target in
            switch target {
            case .project(let id): self.selectedID = id
            case .python(let id): python.requestedEnvironment = id
            case .conversation(let id):
                if let session = chat.sessions.first(where: { $0.id == id }) { chat.select(session) }
            default: break
            }
        }, selectedProjectID: { self.selectedID })
    }

    private func linkedConversationEntries(chat: AIChatStore) -> [WorkspaceEntry] {
        let names = WorkspaceProject.displayNames(projects)
        var order: [UUID] = []
        var projectsByConversation: [UUID: [String]] = [:]
        for project in projects {
            let projectName = names[project.id] ?? project.name
            for reference in project.resources where reference.kind == .conversation {
                if projectsByConversation[reference.objectID] == nil { order.append(reference.objectID) }
                guard projectsByConversation[reference.objectID]?.contains(projectName) != true else { continue }
                projectsByConversation[reference.objectID, default: []].append(projectName)
            }
        }
        return order.compactMap { id in
            guard let session = chat.sessions.first(where: { $0.id == id }), !session.info.isBlank,
                  let projectNames = projectsByConversation[id], !projectNames.isEmpty else { return nil }
            let context = projectNames.map { "“\($0)”" }.joined(separator: "、")
            return WorkspaceEntry(id: .conversation(id), title: session.info.title,
                                  subtitle: "AI 对话 · 项目\(context)")
        }
    }

    func isRunning(_ id: UUID) -> Bool {
        docker.hasSession(id) || runner?.hasProjectRun(id) == true
    }

    func stopPlan(for project: WorkspaceProject) -> ProjectStopPlan? {
        guard projects.contains(project), isRunning(project.id) else { return nil }
        return ProjectStopPlan(project: project, runs: runner?.projectRuns(for: project.id) ?? [],
                               containers: docker.stopPlan(for: project.id))
    }

    /// Resolve before Docker and again after each suspension. Never revalidate tasks we already launched.
    func launch(_ plan: ProjectLaunchPlan, resolve: (ProjectReference) -> ProjectAction?,
                perform: (ProjectAction) async throws -> Void) async {
        guard !isBusy, !isRunning(plan.id) else { return }
        launching = plan.id
        stopping = false
        clearNotice()
        defer { launching = nil; launchProgress = nil; stopping = false }
        var completed = 0
        var startedCommand = false
        let project = plan.project
        let progress = { (text: String) in self.launchProgress = text }
        func check() throws {
            try Task.checkCancellation()
            guard !stopping, selectedID == plan.id, !terminating else { throw CancellationError() }
        }
        func validatePending() throws {
            try check()
            for pending in plan.actions[completed...] {
                guard resolve(pending.reference) == pending.action else { throw ProjectError.changed }
            }
        }
        do {
            guard projects.contains(project) else { throw ProjectError.changed }
            if !project.dockerContainers.isEmpty {
                try validatePending()
                try await docker.prepare(project, check: check, progress: progress)
                try check()
            }
            for entry in plan.actions {
                if completed > 0 { await Task.yield() }
                try validatePending()
                launchProgress = "正在启动 \(completed + 1)/\(plan.actions.count) · \(entry.action.name)"
                try await perform(entry.action)
                if case .run = entry.action { startedCommand = true }
                completed += 1
            }
            if project.dockerContainers.isEmpty { showNotice("“\(project.name)”已启动 \(completed) 项。", severity: .success) }
            else {
                let actions = completed == 0 ? "" : "，已启动 \(completed) 项"
                showNotice("“\(project.name)”的 \(project.dockerContainers.count) 个容器已就绪\(actions)。", severity: .success)
            }
        } catch {
            let count = plan.actions.isEmpty ? "" : "已启动 \(completed)/\(plan.actions.count) 项，"
            let reason = error is CancellationError ? "已取消后续启动。" : "后续操作已停止。\(error.localizedDescription)"
            var message = "“\(project.name)”" + count + reason
            let cleanup: ProjectDockerManager.Release?
            if !startedCommand, docker.hasSession(plan.id) {
                stopping = true
                // Switching pages cancels the launch task. Cleanup must still reach Docker.
                let result = await Task { await docker.release(plan.id, progress: progress) }.value
                message += result.message
                cleanup = result
            } else if startedCommand, isRunning(plan.id) {
                message += "可点「停止项目」结束已启动的服务。"
                cleanup = nil
            } else {
                cleanup = nil
            }
            let severity: AppSeverity
            if let cleanup, !cleanup.failed.isEmpty { severity = .error }
            else if error is CancellationError || completed > 0 || cleanup?.changed.isEmpty == false { severity = .warning }
            else { severity = .error }
            showNotice(message, severity: severity)
        }
    }

    func stopLaunching() {
        if launching != nil { stopping = true }
    }

    func stop(_ plan: ProjectStopPlan) async {
        guard !isBusy else { return }
        guard stopPlan(for: plan.project) == plan else {
            showNotice("项目的运行状态已变更，请重新核对后停止。", severity: .warning)
            return
        }
        closing = plan.id
        clearNotice()
        defer { closing = nil; launchProgress = nil }
        if let runner, !plan.runs.isEmpty {
            launchProgress = "正在停止“\(plan.project.name)”的命令任务…"
            guard await runner.stopProjectRuns(plan.runs, projectID: plan.id) else {
                showNotice("“\(plan.project.name)”的命令尚未全部退出。已保留容器，请稍后重试「停止项目」。", severity: .error)
                return
            }
        }
        let result = await docker.release(plan.id) { self.launchProgress = $0 }
        let summary = result.failed.isEmpty ? "已停止项目“\(plan.project.name)”。" : "“\(plan.project.name)”尚未完全停止。"
        let severity: AppSeverity = !result.failed.isEmpty ? .error : (result.changed.isEmpty ? .success : .warning)
        showNotice(summary + result.message, severity: severity)
    }

    var terminationNotice: String? {
        if launching != nil || closing != nil { return "项目正在启停，退出时会取消后续启动并清理项目容器。" }
        guard docker.hasManagedContainers else { return nil }
        return "将停止项目启动的 Docker 容器，仍有后台或登录任务在运行的项目会保留容器。"
    }

    func beginTermination() {
        terminating = true
        stopLaunching()
    }

    /// Called after RunnerStore has stopped temporary tasks. Live persistent runs retain their dependencies.
    func finishTermination(timeout: Duration = .seconds(20)) async -> [String] {
        let deadline = ContinuousClock.now + timeout
        while launching != nil || closing != nil {
            guard .now < deadline, !Task.isCancelled else { return ["项目启停尚未完成，请在 Docker 中检查容器状态。"] }
            try? await Task.sleep(for: .milliseconds(50))
        }
        var issues: [String] = []
        for id in docker.projectIDs {
            if let runner, let project = projects.first(where: { $0.id == id }) {
                if project.startup.contains(where: { $0.kind == .task && runner.hasPersistentRun($0.objectID) }) { continue }
                if !runner.projectRuns(for: id).isEmpty {
                    issues.append("“\(project.name)”的命令尚未退出，已保留容器。")
                    continue
                }
            }
            // Bound the entire quit path even if Docker disconnects with many outstanding containers.
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                issues.append("清理项目容器超时，请在 Docker 中检查容器状态。")
                break
            }
            let release = Task { await docker.release(id) { self.launchProgress = $0 } }
            let timer = Task {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                release.cancel()
            }
            let result = await release.value
            timer.cancel()
            if !result.failed.isEmpty { issues.append("未能停止容器 \(result.failed.joined(separator: "、"))。") }
        }
        launchProgress = nil
        return issues
    }
}

enum ProjectError: LocalizedError {
    case invalid, unavailable, changed, running
    var errorDescription: String? {
        switch self {
        case .invalid: "请检查项目名称和关联资源。"
        case .unavailable: "启动项已失效、正在运行或已暂停。请检查项目的启动项。"
        case .changed: "启动项已变更，请重新检查后启动。"
        case .running: "项目正在运行。请先停止项目，再更改启动设置或删除项目。"
        }
    }
}

/// Run these local checks when reviewing a batch and again immediately before dispatch.
/// No file is opened in another application and no command is executed during review.
enum ProjectPreflight {
    static func canStart(_ task: RunnerTask, runner: RunnerStore) -> Bool {
        guard !task.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !task.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        do {
            _ = try runner.pythonEnvironment(for: task)
            let path = (task.workingDirectoryPath as NSString).expandingTildeInPath
            try SecurityScopedBookmarkService.withAccess(to: task.workingDirectoryBookmark,
                                                        fallbackURL: URL(fileURLWithPath: path, isDirectory: true)) { resolved in
                _ = try RunnerApprovedDirectory(savedPath: task.workingDirectoryPath, resolvedURL: resolved)
            }
            return true
        } catch { return false }
    }

    static func matchesTarget(_ item: LaunchItem) -> Bool {
        switch item.target {
        case .website(let raw): return LaunchpadOpenService.normalizedWebsiteURL(from: raw) != nil
        case .directory(let path):
            guard path.hasPrefix("/") else { return false }
            let expected = URL(fileURLWithPath: path, isDirectory: true)
            return (try? SecurityScopedBookmarkService.withAccess(to: item.bookmarkData, fallbackURL: expected) { resolved in
                var isDirectory: ObjCBool = false
                return resolved.standardizedFileURL.path == expected.standardizedFileURL.path &&
                    FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory) && isDirectory.boolValue
            }) == true
        case .application(let identifier, let path):
            guard let resolved = try? LaunchpadOpenService.resolveApplicationURL(bundleIdentifier: identifier, path: path,
                                                                                 bookmarkData: item.bookmarkData) else { return false }
            let granted = resolved.startAccessingSecurityScopedResource()
            defer { if granted { resolved.stopAccessingSecurityScopedResource() } }
            if let path, URL(fileURLWithPath: path).standardizedFileURL.path != resolved.standardizedFileURL.path { return false }
            guard let app = Bundle(url: resolved), app.executableURL != nil else { return false }
            return identifier.isEmpty || app.bundleIdentifier == identifier
        }
    }
}

enum ProjectAction: Equatable {
    case launch(LaunchItem), run(RunnerTask)

    var name: String {
        switch self { case .launch(let item): item.name; case .run(let task): task.name }
    }

    var reference: ProjectReference {
        switch self {
        case .launch(let item): .init(kind: .shortcut, objectID: item.id)
        case .run(let task): .init(kind: .task, objectID: task.id)
        }
    }

    var summary: String {
        switch self {
        case .run(let task):
            let environment = task.pythonEnvironmentPath.map { "\nPython · \($0)" } ?? ""
            return "\(task.launchMode.title) · \(task.workingDirectoryPath)\(environment)\n\(TerminalAISecretRedactor.redact(task.command))"
        case .launch(let item):
            switch item.target {
            case let .application(identifier, path): return path ?? identifier
            case let .directory(path): return path
            case let .website(url): return URL(string: url)?.host ?? "网站"
            }
        }
    }
}

struct ProjectLaunchPlan: Identifiable, Equatable {
    struct Entry: Identifiable, Equatable {
        let reference: ProjectReference
        let action: ProjectAction
        var id: ProjectReference { reference }
    }
    let project: WorkspaceProject
    let actions: [Entry]
    var id: UUID { project.id }

    init(project: WorkspaceProject, resolve: (ProjectReference) -> ProjectAction?) throws {
        guard project.isValid, project.hasStartup else { throw ProjectError.invalid }
        self.project = project
        actions = try project.orderedStartup.map { ref in
            guard let action = resolve(ref), action.reference == ref else { throw ProjectError.unavailable }
            return Entry(reference: ref, action: action)
        }
    }
}

extension EnvironmentValues {
    @Entry var workspaceProjects: ProjectStore? = nil
}
