import XCTest
@testable import inchspace

@MainActor
final class ProjectNavigationTests: XCTestCase {
    private func directory() throws -> URL {
        let root = URL.temporaryDirectory.appendingPathComponent("ProjectReview-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testSidebarAndRestoredProjectVisitsRestoreActualSelectionInBothDirections() {
        let a = UUID(), b = UUID()
        for initial in [SidebarDestination.overview, .projects] {
            var window = WorkspaceNavigation()
            window.visit(from: initial, to: .projects, selectedProjectID: a)
            window.history.visit(from: .projects, target: .project(b), selectedProjectID: a)
            XCTAssertEqual(window.history.moveTarget(.back) { _ in true }, .project(a))
            XCTAssertEqual(window.history.moveTarget(.forward) { _ in true }, .project(b))
            window.history.visit(from: .projects, target: .tool(.projects), selectedProjectID: b)
            XCTAssertEqual(window.history.moveTarget(.back) { _ in true }, .project(a))
        }
    }

    func testSaveRecordsSelectionWithoutReopeningAProjectAfterNavigation() {
        let a = UUID(), b = UUID()
        var window = WorkspaceNavigation()
        window.visit(from: .overview, to: .projects, selectedProjectID: a)
        XCTAssertTrue(window.recordProject(b, on: .projects, selectedID: b))
        XCTAssertFalse(window.recordProject(a, on: .projects, selectedID: b))
        window.visit(from: .projects, to: .runner)
        XCTAssertFalse(window.recordProject(b, on: .runner, selectedID: b))
        XCTAssertEqual(window.openPages, [.projects, .runner])
        XCTAssertEqual(window.history.moveTarget(.back) { _ in true }, .project(b))
        XCTAssertEqual(window.history.moveTarget(.back) { _ in true }, .project(a))
        XCTAssertEqual(window.history.moveTarget(.back) { _ in true }, .tool(.overview))
    }

    func testFirstProjectReplacesTheEmptyPageInHistory() {
        let id = UUID()
        var window = WorkspaceNavigation()
        window.visit(from: .overview, to: .projects)
        XCTAssertTrue(window.recordProject(id, on: .projects, selectedID: id))
        XCTAssertEqual(window.history.moveTarget(.back) { _ in true }, .tool(.overview))
        XCTAssertEqual(window.history.moveTarget(.forward) { _ in true }, .project(id))
    }

    func testTemplateDraftPreservesAllReferencesButDoesNotInheritLaunchOrPin() throws {
        let shared = UUID()
        let refs = ProjectReference.Kind.allCases.map { ProjectReference(kind: $0, objectID: shared) }
        let original = WorkspaceProject(name: "API", pinned: true, resources: refs, startup: Set(refs.filter(\.launchable)))
        let drafts = [original, WorkspaceProject(name: "api"), WorkspaceProject(name: "api 副本"),
                      WorkspaceProject(name: "API 副本 2")]
        var draft = original.templateDraft(among: drafts)
        XCTAssertEqual(draft.name, "API 副本 3")
        XCTAssertNotEqual(draft.id, original.id)
        XCTAssertNotEqual(draft.id, original.templateDraft(among: drafts).id)
        XCTAssertTrue(draft.isValid)
        XCTAssertEqual(draft.resources, original.resources)
        XCTAssertFalse(draft.pinned)
        XCTAssertTrue(draft.startup.isEmpty)
        XCTAssertThrowsError(try ProjectLaunchPlan(project: draft) { _ in XCTFail("模板不能直接启动"); return nil })

        let missing = try XCTUnwrap(draft.resources.first { $0.kind == .shortcut })
        let replacement = ProjectReference(kind: .shortcut, objectID: UUID())
        draft.replace(missing, with: replacement)
        XCTAssertFalse(draft.startup.contains(replacement))
        XCTAssertTrue(original.startup.contains(missing))
        XCTAssertEqual(original.resources, refs)
        let blank = WorkspaceProject(name: "空项目").templateDraft(among: [])
        XCTAssertTrue(blank.resources.isEmpty && blank.isValid)
    }

    func testTemplateDoesNotWriteOrNavigateUntilSavedAndCreatesAnIndependentProject() throws {
        let url = try directory().appending(path: "projects.json")
        let store = ProjectStore(url: url)
        let task = ProjectReference(kind: .task, objectID: UUID())
        let original = WorkspaceProject(name: "文档站", pinned: true, resources: [task], startup: [task])
        try store.save(original)
        let bytes = try Data(contentsOf: url)
        var draft = original.templateDraft(among: store.projects)
        XCTAssertEqual(draft.name, "文档站 副本")
        draft.name = "   "
        XCTAssertThrowsError(try store.save(draft))
        XCTAssertEqual(store.selectedID, original.id)
        XCTAssertEqual(store.projects, [original])
        XCTAssertEqual(try Data(contentsOf: url), bytes)

        draft.name = "预览站"
        try store.save(draft)
        XCTAssertEqual(store.selectedID, draft.id)
        XCTAssertEqual(ProjectStore(url: url).projects, [original, draft])
        try store.remove(draft.id)
        XCTAssertEqual(ProjectStore(url: url).projects, [original])
    }

    func testLateOpenCannotVerifyAReplacedShortcutOrNewBookmark() throws {
        let persistence = LaunchpadPersistenceService(fileURL: try directory().appending(path: "library.json"))
        let shortcut = LaunchItem(name: "Documents", category: .directory, target: .directory(path: "/fixture/documents"))
        try persistence.save(LaunchpadLibrary(items: [shortcut]))
        let library = LaunchpadRepository(persistence: persistence)
        XCTAssertTrue(library.stillTargets(shortcut))
        library.renameItem(id: shortcut.id, to: "Docs")
        XCTAssertTrue(library.stillTargets(shortcut))
        try library.updateItem(id: shortcut.id, target: .directory(path: "/fixture/renamed"))
        XCTAssertFalse(library.stillTargets(shortcut))
        let replaced = try XCTUnwrap(library.item(withID: shortcut.id))
        try library.updateItem(id: shortcut.id, bookmarkData: Data([1]))
        XCTAssertFalse(library.stillTargets(replaced))
        library.saveImmediately()
    }

    func testNativeRebindLabelsKeepGroupsAndSameNameNumbersAndSkipBrokenShortcuts() {
        let old = ProjectReference(kind: .shortcut, objectID: UUID())
        func shortcut(_ context: String, broken: Bool = false) -> ProjectResource {
            let id = UUID()
            return .init(id: .init(kind: .shortcut, objectID: id),
                         entry: .init(id: .shortcut(id, .directory), title: "发布文档", subtitle: context), problem: broken)
        }
        let rows = ProjectResource.distinguished([shortcut("目录 · 甲组"), shortcut("目录 · 乙组"),
                                                  shortcut("目录 · 乙组"), shortcut("目录 · 失效", broken: true)])
        let project = WorkspaceProject(name: "测试", resources: [old, rows[0].id])
        let options = ProjectResource.replacements(for: old, in: project, catalog: rows)
        XCTAssertEqual(options.map(\.menuTitle), ["发布文档 · 目录 · 乙组 · 同名 1/2", "发布文档 · 目录 · 乙组 · 同名 2/2"])
        let other = WorkspaceProject(name: project.name)
        let names = WorkspaceProject.displayNames([project, other])
        XCTAssertEqual(names[project.id], "测试 · 1/2")
        XCTAssertEqual(names[other.id], "测试 · 2/2")
    }

    func testExactToolNamesWinOverRecentLaunchpadMatches() {
        let tool = WorkspaceEntry.tool(.terminal)
        let partial = WorkspaceEntry(id: .shortcut(UUID(), .directory), title: tool.title + "文档", subtitle: "目录")
        let exact = WorkspaceEntry(id: .shortcut(UUID(), .directory), title: tool.title, subtitle: "目录")
        let index = WorkspaceSearchIndex()
        let result = index.matches(tool.title, entries: [partial, exact, tool], from: .workspace, recent: [partial.id])
        XCTAssertEqual(result.map(\.id), [tool.id, exact.id, partial.id])
    }

    func testStartupMovesSwapOnlyAdjacentStartupSlotsInTheDraft() {
        let first = ProjectReference(kind: .shortcut, objectID: UUID())
        let second = ProjectReference(kind: .task, objectID: UUID())
        let last = ProjectReference(kind: .task, objectID: UUID())
        let server = ProjectReference(kind: .server, objectID: UUID())
        let unchecked = ProjectReference(kind: .shortcut, objectID: second.objectID)
        let original = WorkspaceProject(name: "Docs", resources: [first, server, second, unchecked, last],
                                        startup: [last, first, second])
        var draft = original
        draft.moveStartup(last, by: -1)
        XCTAssertEqual(draft.resources, [first, server, last, unchecked, second])
        draft.moveStartup(first, by: 1)
        XCTAssertEqual(draft.resources, [last, server, first, unchecked, second])
        XCTAssertEqual(draft.orderedStartup, [last, first, second])
        XCTAssertEqual(draft.startup, original.startup)
        XCTAssertEqual(original.orderedStartup, [first, second, last])
        XCTAssertTrue(draft.isValid)

        let unchanged = draft
        draft.moveStartup(last, by: -1)
        draft.moveStartup(second, by: 1)
        draft.moveStartup(server, by: 1)
        draft.moveStartup(unchecked, by: -1)
        draft.moveStartup(.init(kind: .task, objectID: UUID()), by: 1)
        XCTAssertEqual(draft, unchanged)
        for offset in [Int.min, -2, 0, 2, Int.max] {
            draft.moveStartup(offset < 0 ? second : last, by: offset)
            XCTAssertEqual(draft, unchanged)
        }
    }

    func testMissingStartupItemStillBlocksLaunchAfterMovingAndRebindRequiresConsent() throws {
        let folder = ProjectAction.launch(.init(name: "Docs", category: .directory, target: .directory(path: "/docs")))
        let missing = ProjectReference(kind: .task, objectID: UUID())
        var project = WorkspaceProject(name: "Docs", resources: [folder.reference, missing], startup: [folder.reference, missing])
        project.moveStartup(missing, by: -1)
        XCTAssertEqual(project.orderedStartup, [missing, folder.reference])
        XCTAssertThrowsError(try ProjectLaunchPlan(project: project) { $0 == folder.reference ? folder : nil })

        let replacement = ProjectReference(kind: .task, objectID: UUID())
        project.replace(missing, with: replacement)
        XCTAssertEqual(project.resources, [replacement, folder.reference])
        XCTAssertEqual(project.startup, [folder.reference])
        let plan = try ProjectLaunchPlan(project: project) { $0 == folder.reference ? folder : nil }
        XCTAssertEqual(plan.actions.map(\.action), [folder])
    }

    func testSavedStartupOrderInvalidatesOldReviewAndDrivesNewReviewAndDispatch() async throws {
        let url = try directory().appending(path: "projects.json")
        let store = ProjectStore(url: url)
        let folder = ProjectAction.launch(.init(name: "Docs", category: .directory, target: .directory(path: "/docs")))
        let preview = ProjectAction.run(.init(name: "Preview", command: "preview", workingDirectoryPath: "/docs",
                                              launchMode: .temporary, environment: []))
        let catalog = [folder.reference: folder, preview.reference: preview]
        let sync = ProjectReference(kind: .sync, objectID: UUID())
        var draft = WorkspaceProject(name: "Docs", resources: [preview.reference, sync, folder.reference],
                                     startup: [folder.reference, preview.reference])
        try store.save(draft)
        let oldReview = try ProjectLaunchPlan(project: draft) { catalog[$0] }
        XCTAssertEqual(oldReview.actions.map(\.action), [preview, folder])
        draft.moveStartup(folder.reference, by: -1)
        XCTAssertEqual(store.projects, [oldReview.project])
        try store.save(draft)

        let restored = ProjectStore(url: url)
        let saved = try XCTUnwrap(restored.projects.first)
        XCTAssertEqual(saved.resources, [folder.reference, sync, preview.reference])
        XCTAssertEqual(saved.startup, oldReview.project.startup)
        await restored.launch(oldReview, resolve: { catalog[$0] }) { _ in XCTFail("Order changed since review") }
        XCTAssertTrue(restored.notice?.contains(ProjectError.changed.localizedDescription) == true)
        let review = try ProjectLaunchPlan(project: saved) { catalog[$0] }
        XCTAssertEqual(review.actions.map(\.action), [folder, preview])
        var dispatched: [ProjectAction] = []
        await restored.launch(review, resolve: { catalog[$0] }) { dispatched.append($0) }
        XCTAssertEqual(dispatched, [folder, preview])
    }

    func testLaunchingStopsBeforeNextItemOnCancelSwitchOrALaterTargetChange() async throws {
        let store = ProjectStore(url: try directory().appending(path: "projects.json"))
        let rows = (0..<3).map { index in
            ProjectAction.launch(.init(name: "Doc \(index)", category: .directory, target: .directory(path: "/fixture-\(index)")))
        }
        let refs = rows.map(\.reference)
        let project = WorkspaceProject(name: "Demo", resources: refs, startup: Set(refs))
        let other = WorkspaceProject(name: "Other")
        try store.save(other)
        try store.save(project)
        for mode in ["cancel", "switch", "change"] {
            store.selectedID = project.id
            var catalog = Dictionary(uniqueKeysWithValues: zip(refs, rows))
            let plan = try ProjectLaunchPlan(project: project) { catalog[$0] }
            var executed: [ProjectReference] = []
            await store.launch(plan, resolve: { catalog[$0] }) { action in
                executed.append(action.reference)
                await Task.yield()
                switch mode {
                case "cancel": store.stopLaunching()
                case "switch": store.selectedID = other.id
                default: catalog[refs[2]] = nil
                }
            }
            XCTAssertEqual(executed, [refs[0]], mode)
            XCTAssertTrue(store.notice?.contains("1/3") == true)
            XCTAssertEqual(store.noticeSeverity, .warning)
            XCTAssertNil(store.launching)
            XCTAssertNil(store.launchProgress)
            XCTAssertFalse(store.stopping)
        }
        XCTAssertThrowsError(try ProjectLaunchPlan(project: project) { _ in rows[1] })
    }

    func testLocalPreflightRefusesMissingPythonAndDirectoryReplacedByFile() throws {
        let root = try directory()
        let runner = RunnerStore(persistence: RunnerPersistence(fileURL: root.appending(path: "runner.json")))
        var task = RunnerTask(name: "Demo", command: ":", workingDirectoryPath: root.path, launchMode: .temporary, environment: [])
        XCTAssertTrue(ProjectPreflight.canStart(task, runner: runner))
        task.pythonEnvironmentID = UUID()
        XCTAssertFalse(ProjectPreflight.canStart(task, runner: runner))
        let target = root.appending(path: "folder")
        let item = LaunchItem(name: "Folder", category: .directory, target: .directory(path: target.path))
        XCTAssertFalse(ProjectPreflight.matchesTarget(item))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        XCTAssertTrue(ProjectPreflight.matchesTarget(item))
        try FileManager.default.removeItem(at: target)
        try Data().write(to: target)
        XCTAssertFalse(ProjectPreflight.matchesTarget(item))
        XCTAssertTrue(runner.history.records.isEmpty)
    }
}
