import XCTest
@testable import inchspace

@MainActor
final class PythonEnvironmentImpactTests: XCTestCase {
    private let first = PythonEnvironment(name: "Demo", path: "/fixture-one", workingDirectory: "/fixture-working")
    private let second = PythonEnvironment(name: "demo", path: "/fixture-two", workingDirectory: "/fixture-working")
    private let other = PythonEnvironment(name: "Demo", path: "/fixture-other", workingDirectory: "/fixture-working")

    private func task(_ environment: PythonEnvironment?, name: String = "构建") -> RunnerTask {
        RunnerTask(name: name, command: "fixture-command --fixture-argument", workingDirectoryPath: "/fixture-task",
                   launchMode: .temporary, environment: [.init(key: "KEY", value: "fixture-secret")],
                   pythonEnvironmentID: environment?.id, pythonEnvironmentPath: environment?.path)
    }

    func testExactUUIDLinksUseFullLibraryNamesResourceRowsAndStartupOrder() throws {
        let group = RunnerTaskGroup(name: "服务")
        var sibling = task(other), bound = task(first), legacy = task(first), unbound = task(nil)
        sibling.groupID = group.id
        bound.groupID = group.id
        bound.pythonEnvironmentPath = "/fixture-old"
        legacy.pythonEnvironmentPath = nil
        unbound.pythonEnvironmentPath = first.path
        let direct = ProjectReference(kind: .python, objectID: first.id)
        let throughTask = ProjectReference(kind: .task, objectID: bound.id)
        let unresolved = ProjectReference(kind: .task, objectID: UUID())
        let wrongKind = ProjectReference(kind: .shortcut, objectID: bound.id)
        let project = WorkspaceProject(name: "WEB", resources: [unresolved, wrongKind, direct, throughTask],
                                       startup: [unresolved, wrongKind, throughTask])
        let unrelated = WorkspaceProject(name: "Web", resources: [.init(kind: .python, objectID: bound.id),
                                                                  .init(kind: .task, objectID: first.id)])
        let impact = try XCTUnwrap(PythonEnvironmentImpact(ids: [first.id], environments: [other, first, second],
                                                         tasks: [sibling, bound, legacy, unbound], groups: [group],
                                                         projects: [unrelated, project]))
        let row = try XCTUnwrap(impact.rows.first)
        XCTAssertEqual(row.name, "Demo · 同名 2/3")
        XCTAssertEqual(row.position, 2)
        XCTAssertEqual(row.directProjects, [.init(id: project.id, name: "WEB · 2/2", position: 3, startupNumber: nil)])
        XCTAssertEqual(row.tasks.map(\.id), [bound.id, legacy.id])
        XCTAssertEqual(row.tasks.map(\.name), ["构建 · 服务 · 同名 2/2", "构建 · 未分组 · 同名 1/2"])
        XCTAssertEqual(row.tasks.map(\.pathMismatch), [true, false])
        XCTAssertEqual(row.tasks.first?.projects, [.init(id: project.id, name: "WEB · 2/2", position: 4, startupNumber: 3)])
        XCTAssertEqual(row.tasks.last?.projects, [])
        XCTAssertFalse(String(reflecting: row).contains("fixture-"))
        XCTAssertFalse(impact.requiresAcknowledgement)
        XCTAssertTrue(impact.canRemove)
    }

    func testCountsAreDistinctAcrossTasksProjectsAndSelectedEnvironments() throws {
        let a = task(first), b = task(second), c = task(first)
        let ta = ProjectReference(kind: .task, objectID: a.id)
        let tb = ProjectReference(kind: .task, objectID: b.id)
        let tc = ProjectReference(kind: .task, objectID: c.id)
        let direct = ProjectReference(kind: .python, objectID: second.id)
        let common = WorkspaceProject(name: "共同", resources: [ta, tb, tc, direct, .init(kind: .python, objectID: first.id)],
                                      startup: [ta, tb])
        let projects = [common, WorkspaceProject(name: "直接", resources: [direct]), WorkspaceProject(name: "经任务", resources: [ta])]
        let impact = try XCTUnwrap(PythonEnvironmentImpact(ids: [first.id, second.id], environments: [second, other, first],
                                                         tasks: [a, b, c], projects: projects))
        XCTAssertEqual(impact.rows.map(\.id), [second.id, first.id])
        XCTAssertEqual(impact.rows.map(\.position), [1, 3])
        XCTAssertEqual(impact.taskCount, 3)
        XCTAssertEqual(impact.directProjectCount, 2)
        XCTAssertEqual(impact.indirectProjectCount, 2)
        XCTAssertEqual(impact.projectCount, 3)
        XCTAssertEqual(impact.startupProjectCount, 1)
        XCTAssertEqual(impact.rows.flatMap(\.tasks).flatMap(\.projects).compactMap(\.startupNumber), [2, 1])
    }

    func testMissingOrDamagedRegistrationsAndRelatedLaunchProtectWholeSelection() throws {
        let bound = task(first)
        let reference = ProjectReference(kind: .task, objectID: bound.id)
        let startup = WorkspaceProject(name: "启动", resources: [reference], startup: [reference])
        let manual = WorkspaceProject(name: "手动", resources: [reference, .init(kind: .python, objectID: first.id)])
        func review(_ ids: Set<UUID>, launching: UUID? = nil, damaged: Bool = false) -> PythonEnvironmentImpact? {
            PythonEnvironmentImpact(ids: ids, environments: [first, second], environmentLoadFailed: damaged,
                                    tasks: [bound], projects: [startup, manual], launching: launching)
        }
        XCTAssertNil(review([]))
        XCTAssertNil(review([first.id, other.id]))
        XCTAssertFalse(try XCTUnwrap(review([first.id], damaged: true)).canRemove)
        let busy = try XCTUnwrap(review([first.id, second.id], launching: startup.id))
        XCTAssertTrue(busy.blocksLaunch)
        XCTAssertFalse(busy.canRemove)
        XCTAssertTrue(try XCTUnwrap(review([second.id], launching: startup.id)).canRemove)
        XCTAssertTrue(try XCTUnwrap(review([first.id], launching: manual.id)).canRemove)
        let unknown = try XCTUnwrap(PythonEnvironmentImpact(ids: [first.id], environments: [first], tasks: nil,
                                                          projects: [startup], launching: startup.id))
        XCTAssertTrue(unknown.blocksLaunch)
    }

    func testSameCountsCannotMaskBindingRegistrationOrResourceChanges() throws {
        var bound = task(first)
        bound.pythonEnvironmentPath = "/fixture-old"
        let ref = ProjectReference(kind: .task, objectID: bound.id)
        let missing = ProjectReference(kind: .shortcut, objectID: UUID())
        var project = WorkspaceProject(name: "服务", resources: [missing, ref], startup: [missing, ref])
        var environment = first
        func review() throws -> PythonEnvironmentImpact {
            try XCTUnwrap(PythonEnvironmentImpact(ids: [first.id], environments: [environment], tasks: [bound], projects: [project]))
        }
        let original = try review()
        bound.pythonEnvironmentPath = "/fixture-new"
        XCTAssertNotEqual(try review(), original)
        bound.pythonEnvironmentPath = "/fixture-old"
        project.startup.remove(missing)
        XCTAssertNotEqual(try review(), original)
        project.startup.insert(missing)
        project.resources.insert(.init(kind: .server, objectID: UUID()), at: 0)
        XCTAssertNotEqual(try review(), original)
        project.resources.removeFirst()
        project.id = UUID()
        XCTAssertNotEqual(try review(), original)
        let sameProject = try review()
        environment.workingDirectory += "-another"
        XCTAssertNotEqual(try review(), sameProject)
        environment.workingDirectory = first.workingDirectory
        environment.terminalTarget = .system
        XCTAssertNotEqual(try review(), sameProject)
        environment.terminalTarget = .builtIn
        environment.path += "/é"
        let composed = try review()
        environment.path = environment.path.decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(try review(), composed)
    }

    private func fixture() throws -> (URL, PythonEnvironmentStore, RunnerStore, ProjectStore) {
        let url = URL.temporaryDirectory.appending(path: "Impact-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let environments = url.appending(path: "environments.json")
        let records = [first, second, other].map { row in
            PythonEnvironment(id: row.id, name: row.name, path: url.appending(path: row.id.uuidString).path,
                              workingDirectory: url.path)
        }
        try JSONEncoder().encode(records).write(to: environments)
        let bound = task(records[0])
        let runner = RunnerPersistence(fileURL: url.appending(path: "tasks.json"))
        try runner.save(RunnerLibrary(tasks: [bound]))
        let reference = ProjectReference(kind: .task, objectID: bound.id)
        let projects = ProjectStore(url: url.appending(path: "projects.json"))
        try projects.save(WorkspaceProject(name: "构建", resources: [.init(kind: .python, objectID: first.id), reference],
                                           startup: [reference]))
        return (url, PythonEnvironmentStore(fileURL: environments), RunnerStore(persistence: runner), projects)
    }

    func testRechecksLiveSelectionAndLinksBeforeRemovingOnlyRegistrations() throws {
        let (url, store, runner, projects) = try fixture()
        let ids: Set = [first.id, second.id]
        let request = try XCTUnwrap(PythonEnvironmentImpact(ids: ids, store: store, runner: runner, projects: projects))
        let original = store.environments
        for changed in [[first.id], [first.id, other.id], [first.id, second.id, other.id]] {
            XCTAssertThrowsError(try request.remove(ids: Set(changed), store: store, runner: runner, projects: projects))
        }
        var changed = try XCTUnwrap(projects.projects.first)
        changed.startup.removeAll()
        try projects.save(changed)
        XCTAssertFalse(request.isCurrent(ids: ids, store: store, runner: runner, projects: projects))
        XCTAssertThrowsError(try request.remove(ids: ids, store: store, runner: runner, projects: projects))
        XCTAssertEqual(store.environments, original)
        let current = try XCTUnwrap(PythonEnvironmentImpact(ids: ids, store: store, runner: runner, projects: projects))
        let paths = [url.appending(path: "tasks.json"), url.appending(path: "projects.json")]
        let files = try paths.map { try Data(contentsOf: $0) }
        try current.remove(ids: ids, store: store, runner: runner, projects: projects)
        XCTAssertEqual(store.environments.map(\.id), [other.id])
        XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, files)
        XCTAssertThrowsError(try current.remove(ids: ids, store: store, runner: runner, projects: projects))
    }

    func testUnknownSourcesKeepAvailableLinksAndNeedSeparateConsent() throws {
        let (url, store, runner, projects) = try fixture()
        let broken = url.appending(path: "broken.json")
        let bytes = Data("[".utf8)
        try bytes.write(to: broken)
        let brokenRunner = RunnerStore(persistence: RunnerPersistence(fileURL: broken))
        let brokenProjects = ProjectStore(url: broken)
        let ids: Set = [first.id]
        let unknownTasks = try XCTUnwrap(PythonEnvironmentImpact(ids: ids, store: store, runner: brokenRunner, projects: projects))
        XCTAssertTrue(unknownTasks.tasksUnknown)
        XCTAssertFalse(unknownTasks.projectsUnknown)
        XCTAssertTrue(unknownTasks.requiresAcknowledgement)
        XCTAssertEqual(unknownTasks.directProjectCount, 1)
        XCTAssertThrowsError(try unknownTasks.remove(ids: ids, store: store, runner: brokenRunner, projects: projects))
        XCTAssertThrowsError(try unknownTasks.remove(ids: ids, store: store, runner: runner, projects: projects,
                                                     acknowledgingUnknown: true))
        let unknownProjects = try XCTUnwrap(PythonEnvironmentImpact(ids: ids, store: store, runner: runner, projects: brokenProjects))
        XCTAssertTrue(unknownProjects.projectsUnknown)
        XCTAssertFalse(unknownProjects.tasksUnknown)
        XCTAssertEqual(unknownProjects.taskCount, 1)
        XCTAssertTrue(unknownProjects.canRemove)
        XCTAssertThrowsError(try unknownProjects.remove(ids: ids, store: store, runner: runner, projects: brokenProjects))
        XCTAssertEqual(store.environments.count, 3)
        try unknownProjects.remove(ids: ids, store: store, runner: runner, projects: brokenProjects, acknowledgingUnknown: true)
        XCTAssertEqual(store.environments.map(\.id), [second.id, other.id])
        XCTAssertEqual(try Data(contentsOf: broken), bytes)
    }

    func testFailedSaveKeepsFullSelectionAndAReboundTaskRequiresFreshReview() throws {
        let (url, store, runner, projects) = try fixture()
        let ids: Set = [first.id, second.id]
        let original = store.environments
        let request = try XCTUnwrap(PythonEnvironmentImpact(ids: ids, store: store, runner: runner, projects: projects))
        let path = url.appending(path: "environments.json")
        let backup = url.appending(path: "original.json")
        try FileManager.default.moveItem(at: path, to: backup)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        XCTAssertThrowsError(try request.remove(ids: ids, store: store, runner: runner, projects: projects))
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.environments, original)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.moveItem(at: backup, to: path)

        var rebound = try XCTUnwrap(runner.tasks.first)
        rebound.pythonEnvironmentID = second.id
        rebound.pythonEnvironmentPath = try XCTUnwrap(original.first { $0.id == second.id }).path
        try runner.saveTask(rebound, editing: true)
        let current = try XCTUnwrap(PythonEnvironmentImpact(ids: ids, store: store, runner: runner, projects: projects))
        XCTAssertEqual(current.taskCount, request.taskCount)
        XCTAssertEqual(current.projectCount, request.projectCount)
        XCTAssertFalse(request.isCurrent(ids: ids, store: store, runner: runner, projects: projects))
        XCTAssertThrowsError(try request.remove(ids: ids, store: store, runner: runner, projects: projects))
        XCTAssertEqual(store.environments, original)
        XCTAssertEqual(try JSONDecoder().decode([PythonEnvironment].self, from: Data(contentsOf: path)), original)
    }
}
