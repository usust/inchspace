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

    var orderedStartup: [ProjectReference] { resources.filter(startup.contains) }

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
        Set(resources).count == resources.count && startup.isSubset(of: resources) && startup.allSatisfy(\.launchable)
    }
}

@MainActor
final class ProjectStore: ObservableObject {
    @Published private(set) var projects: [WorkspaceProject] = []
    @Published private(set) var loadFailed = false
    @Published var selectedID: UUID?
    @Published var notice: String?
    @Published private(set) var launching: UUID?
    @Published private(set) var launchProgress: String?
    @Published private(set) var stopping = false
    private let url: URL

    init(url: URL? = nil) {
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
            notice = "项目无法读取，已保留原文件并停止写入。\(error.localizedDescription)"
        }
    }

    func save(_ draft: WorkspaceProject) throws {
        var project = draft
        project.name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard project.isValid else { throw ProjectError.invalid }
        var next = projects
        if let index = next.firstIndex(where: { $0.id == project.id }) { next[index] = project }
        else { next.append(project) }
        try persist(next)
        selectedID = project.id
    }

    func remove(_ id: UUID) throws {
        try persist(projects.filter { $0.id != id })
        if selectedID == id { selectedID = projects.first?.id }
    }

    private func persist(_ value: [WorkspaceProject]) throws {
        guard !loadFailed, launching == nil else { throw ProjectError.invalid }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PrivateFile.writeAtomically(JSONEncoder().encode(value), to: url)
        projects = value
        notice = nil
    }

    func extras(python: PythonEnvironmentStore, chat: AIChatStore) -> WorkspaceExtras {
        WorkspaceExtras(entries: {
            let names = WorkspaceProject.displayNames(self.projects)
            return self.projects.map { project in
                let suffix = names[project.id].map { String($0.dropFirst(project.name.count)) } ?? ""
                return WorkspaceEntry(id: .project(project.id), title: project.name,
                                      subtitle: "项目\(suffix) · \(project.resources.count) 项资源")
            } +
            python.environments.map { WorkspaceEntry(id: .python($0.id), title: $0.name, subtitle: "Python 环境") }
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

    /// Resolve both before starting and after every suspension. Changed commands require a fresh review.
    func launch(_ plan: ProjectLaunchPlan, resolve: (ProjectReference) -> ProjectAction?,
                perform: (ProjectAction) async throws -> Void) async {
        guard launching == nil else { return }
        launching = plan.project.id
        stopping = false
        notice = nil
        defer { launching = nil; launchProgress = nil; stopping = false }
        var completed = 0
        do {
            guard projects.contains(plan.project) else { throw ProjectError.changed }
            for (index, entry) in plan.actions.enumerated() {
                if index > 0 { await Task.yield() }
                try Task.checkCancellation()
                guard !stopping, selectedID == plan.project.id else { throw CancellationError() }
                // Earlier operations may have suspended while another tool changed a later target.
                // Revalidate the remaining batch without rechecking tasks we already started.
                for pending in plan.actions[index...] {
                    guard resolve(pending.reference) == pending.action else { throw ProjectError.changed }
                }
                launchProgress = "正在启动 \(index + 1)/\(plan.actions.count) · \(entry.action.name)"
                try await perform(entry.action)
                completed += 1
            }
            notice = "“\(plan.project.name)”已启动 \(completed) 项。"
        } catch is CancellationError {
            notice = "“\(plan.project.name)”已启动 \(completed)/\(plan.actions.count) 项，已取消后续启动。"
        } catch {
            notice = "“\(plan.project.name)”已启动 \(completed)/\(plan.actions.count) 项，后续操作已停止。\(error.localizedDescription)"
        }
    }

    func stopLaunching() {
        if launching != nil { stopping = true }
    }
}

enum ProjectError: LocalizedError {
    case invalid, unavailable, changed
    var errorDescription: String? {
        switch self {
        case .invalid: "请检查项目名称和关联资源。"
        case .unavailable: "启动项已失效、正在运行或已暂停。请检查项目的启动项。"
        case .changed: "启动项已变更，请重新检查后启动。"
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
        guard project.isValid, !project.startup.isEmpty else { throw ProjectError.invalid }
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
