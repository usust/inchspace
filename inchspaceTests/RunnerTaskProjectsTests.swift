import XCTest
@testable import inchspace

@MainActor
final class RunnerTaskProjectsTests: XCTestCase {
    private let task = RunnerTask(name: "构建", command: "fixture-command", workingDirectoryPath: "/fixture-path",
                                  launchMode: .temporary, environment: [.init(key: "FIXTURE", value: "fixture-secret")],
                                  createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    private var reference: ProjectReference { .init(kind: .task, objectID: task.id) }

    private func directory() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "RunnerTaskProjects-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func runner(in directory: URL, damagedHistory: Bool = false) throws -> RunnerStore {
        let persistence = RunnerPersistence(fileURL: directory.appending(path: "tasks.json"))
        var sibling = task
        sibling.id = UUID()
        try persistence.save(RunnerLibrary(tasks: [task, sibling]))
        var history = RunnerHistory()
        history.retainOutput(true, for: task.id)
        history.record(RunnerRun(taskID: task.id, startedAt: task.createdAt, finishedAt: task.createdAt,
                                 exitCode: 0, result: .completed, output: "fixture-output"))
        let data = damagedHistory ? Data("[".utf8) : try JSONEncoder().encode(history)
        try data.write(to: persistence.historyURL)
        return RunnerStore(persistence: persistence)
    }

    func testExactReferencesKeepFullLibraryNamesAndStartupPositions() throws {
        let directory = try directory()
        let store = try runner(in: directory)
        let projects = ProjectStore(url: directory.appending(path: "projects.json"))
        let sameUUID = ProjectReference(kind: .shortcut, objectID: task.id)
        let missing = ProjectReference(kind: .task, objectID: UUID())
        let unrelated = WorkspaceProject(name: "Web", resources: [sameUUID], startup: [sameUUID])
        let first = WorkspaceProject(name: "web", resources: [missing, sameUUID, reference], startup: [missing, sameUUID, reference])
        let second = WorkspaceProject(name: "Web", resources: [reference])
        for project in [unrelated, first, second] { try projects.save(project) }
        let index = RunnerTaskProjects(projects.projects)
        XCTAssertTrue(index[store.tasks[1].id].isEmpty)
        let links = index[task.id]
        XCTAssertEqual(links.map(\.id), [first.id, second.id])
        XCTAssertEqual(links.map(\.title), ["web · 2/3 · 启动项 3", "Web · 3/3"])
        let link = try XCTUnwrap(links.first)
        XCTAssertEqual(link.target(for: task.id, store: store, projects: projects), .project(first.id))
        XCTAssertNil(link.target(for: store.tasks[1].id, store: store, projects: projects))
        XCTAssertEqual(projects.selectedID, second.id)
        XCTAssertNil(projects.launching)
        XCTAssertEqual(store.snapshots[task.id]?.state, .stopped)
        var edited = first
        edited.setLinked(false, reference)
        try projects.save(edited)
        XCTAssertNil(link.target(for: task.id, store: store, projects: projects))
    }

    func testConfirmationShowsCountsOnlyAndPreservesReferencesAndOtherTasks() throws {
        let directory = try directory()
        let store = try runner(in: directory)
        let url = directory.appending(path: "projects.json")
        let projects = ProjectStore(url: url)
        try projects.save(WorkspaceProject(name: "fixture-one", resources: [reference], startup: [reference]))
        try projects.save(WorkspaceProject(name: "fixture-two", resources: [reference]))
        let bytes = try Data(contentsOf: url)
        let request = try XCTUnwrap(RunnerTaskDeletionRequest(task: task, store: store, projects: projects))
        XCTAssertTrue(request.title.contains("构建 · 未分组 · 同名 1/2"))
        for detail in ["关联 2 个项目", "其中 1 个", "启动项", "保留失效", "保留的输出", "工作目录及文件会保留"] {
            XCTAssertTrue(request.message.contains(detail))
        }
        XCTAssertFalse((request.title + request.message).contains("fixture-"))
        let link = try XCTUnwrap(RunnerTaskProjects(projects.projects)[task.id].first)
        let other = store.tasks[1]
        request.confirm(store: store, projects: projects)
        XCTAssertEqual(store.tasks, [other])
        XCTAssertNil(store.snapshots[task.id])
        XCTAssertFalse(store.history.retaining.contains(task.id))
        XCTAssertTrue(store.history.runs(task.id).isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(projects.projects[0].orderedStartup, [reference])
        XCTAssertNil(link.target(for: task.id, store: store, projects: projects))
    }

    func testReorderedStartupOrReplacementProjectWithSameCountRequiresFreshReview() throws {
        let directory = try directory()
        let store = try runner(in: directory)
        let projects = ProjectStore(url: directory.appending(path: "projects.json"))
        let other = ProjectReference(kind: .shortcut, objectID: UUID())
        var project = WorkspaceProject(name: "Web", resources: [other, reference], startup: [other, reference])
        try projects.save(project)
        let request = try XCTUnwrap(RunnerTaskDeletionRequest(task: task, store: store, projects: projects))
        project.moveStartup(reference, by: -1)
        try projects.save(project)
        request.confirm(store: store, projects: projects)
        XCTAssertTrue(store.tasks.contains(task))
        XCTAssertTrue(store.presentedError?.message.contains("重新核对") == true)
        store.presentedError = nil
        try projects.remove(project.id)
        project.moveStartup(reference, by: 1)
        project.id = UUID()
        try projects.save(project)
        request.confirm(store: store, projects: projects)
        XCTAssertTrue(store.tasks.contains(task))
        XCTAssertNotNil(store.presentedError)
        XCTAssertEqual(store.history.runs(task.id).count, 1)
    }

    func testTaskRecipeAndHistoryChangesInvalidateConfirmationWithoutTouchingProjects() throws {
        let directory = try directory()
        let store = try runner(in: directory)
        let projects = ProjectStore(url: directory.appending(path: "projects.json"))
        let request = try XCTUnwrap(RunnerTaskDeletionRequest(task: task, store: store, projects: projects))
        XCTAssertFalse(request.message.contains("关联"))
        var edited = task
        edited.command = "fixture-updated"
        try store.saveTask(edited, editing: true)
        request.confirm(store: store, projects: projects)
        XCTAssertTrue(store.tasks.contains(edited))
        XCTAssertNotNil(store.presentedError)
        XCTAssertNil(RunnerTaskDeletionRequest(task: task, store: store, projects: projects))
        let next = try XCTUnwrap(RunnerTaskDeletionRequest(task: edited, store: store, projects: projects))
        store.presentedError = nil
        XCTAssertTrue(store.clearHistory(task.id))
        next.confirm(store: store, projects: projects)
        XCTAssertTrue(store.tasks.contains(edited))
        XCTAssertNotNil(store.presentedError)
    }

    func testUnavailableLibraryIsUnknownAndCorruptHistoryIsNotOverwritten() throws {
        let directory = try directory()
        let store = try runner(in: directory, damagedHistory: true)
        let url = directory.appending(path: "projects.json")
        let empty = ProjectStore(url: url)
        let corrupt = Data("[".utf8)
        try corrupt.write(to: url)
        let unavailable = ProjectStore(url: url)
        XCTAssertTrue(unavailable.loadFailed)
        XCTAssertNil(RunnerTaskProjects.current(for: task.id, projects: unavailable))
        XCTAssertNil(RunnerTaskProjects.current(for: task.id, projects: nil))
        XCTAssertEqual(RunnerTaskProjects.current(for: task.id, projects: empty), [])
        let request = try XCTUnwrap(RunnerTaskDeletionRequest(task: task, store: store, projects: unavailable))
        XCTAssertTrue(request.message.contains("无法核对关联项目"))
        XCTAssertTrue(request.message.contains("原历史文件会保留"))
        request.confirm(store: store, projects: empty)
        XCTAssertTrue(store.tasks.contains(task))
        XCTAssertNotNil(store.presentedError)
        let current = try XCTUnwrap(RunnerTaskDeletionRequest(task: task, store: store, projects: unavailable))
        current.confirm(store: store, projects: unavailable)
        XCTAssertFalse(store.tasks.contains(task))
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
        XCTAssertEqual(try Data(contentsOf: directory.appending(path: "tasks.json.runs.json")), corrupt)
    }
}
