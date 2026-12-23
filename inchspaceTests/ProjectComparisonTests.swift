import XCTest
@testable import inchspace

@MainActor
final class ProjectComparisonTests: XCTestCase {
    private func library(_ projects: [WorkspaceProject]) throws -> (ProjectStore, URL) {
        let root = URL.temporaryDirectory.appending(path: "ProjectComparison-\(UUID())", directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "projects.json")
        let store = ProjectStore(url: file)
        for project in projects { try store.save(project) }
        store.selectedID = projects.first?.id
        return (store, file)
    }

    func testMatchingUsesKindAndIDAndPreservesEachProjectsOrderIncludingMissingReferences() throws {
        let id = UUID()
        let task = ProjectReference(kind: .task, objectID: id)
        let shortcut = ProjectReference(kind: .shortcut, objectID: id)
        let server = ProjectReference(kind: .server, objectID: id)
        let missing = ProjectReference(kind: .task, objectID: UUID())
        let extra = ProjectReference(kind: .task, objectID: UUID())
        let a = WorkspaceProject(name: "甲", resources: [task, server, missing], startup: [task, missing])
        let b = WorkspaceProject(name: "乙", resources: [shortcut, missing, server, extra], startup: [shortcut, missing, extra])
        let (store, _) = try library([a, b])
        let view = try XCTUnwrap(ProjectComparison(sourceID: a.id, in: store, catalog: []))
        XCTAssertEqual(view.rows.map(\.id), [task, server, missing, shortcut, extra])
        XCTAssertEqual(view.rows.filter { $0.matches(.onlyA) }.map(\.id), [task])
        XCTAssertEqual(view.rows.filter { $0.matches(.shared) }.map(\.id), [server, missing])
        XCTAssertEqual(view.rows.filter { $0.matches(.onlyB) }.map(\.id), [shortcut, extra])
        XCTAssertEqual(view.count(.all), 5)
        XCTAssertEqual(view.count(.startup), 0)
        XCTAssertEqual(view.rows.map(\.a), [.numbered(1), .unsupported, .numbered(2), .unlinked, .unlinked])
        XCTAssertEqual(view.rows.map(\.b), [.unlinked, .unsupported, .numbered(2), .numbered(1), .numbered(3)])
        XCTAssertTrue(view.rows.allSatisfy { $0.warning == "关联失效" })
        XCTAssertEqual(view.rows.map(\.qualifier), ["1/3", nil, "2/3", nil, "3/3"])
    }

    func testStartupDifferenceIsASubsetOfSharedAndComparesActualPositions() throws {
        let first = ProjectReference(kind: .task, objectID: UUID())
        let second = ProjectReference(kind: .shortcut, objectID: UUID())
        let third = ProjectReference(kind: .task, objectID: UUID())
        let absent = ProjectReference(kind: .task, objectID: UUID())
        let a = WorkspaceProject(name: "甲", resources: [first, second, third, absent], startup: [first, second, third, absent])
        let b = WorkspaceProject(name: "乙", resources: [second, first, third], startup: [first, second])
        let c = WorkspaceProject(name: "丙", resources: [third, absent, first], startup: [first, absent])
        let (store, _) = try library([a, b, c])
        let comparison = try XCTUnwrap(ProjectComparison(sourceID: a.id, in: store, catalog: []))
        XCTAssertEqual(comparison.count(.startup), 3)
        XCTAssertEqual(comparison.rows.filter { $0.matches(.startup) }.map(\.id), [first, second, third])
        XCTAssertEqual(comparison.rows.map(\.b), [.numbered(2), .numbered(1), .unchecked, .unlinked])
        XCTAssertTrue(comparison.select(c.id, requestID: comparison.id, in: store, catalog: []))
        XCTAssertEqual(comparison.rows.filter { $0.matches(.startup) }.map(\.id), [first, third, absent])
        XCTAssertTrue(comparison.rows.filter(\.startupDiffers).allSatisfy { $0.matches(.shared) })
        XCTAssertEqual(comparison.rows.map(\.b), [.numbered(2), .unlinked, .unchecked, .numbered(1)])
    }

    func testTemplateAndRebindingAreIndependentAndComparisonNeverWritesOrChangesSelection() throws {
        let original = ProjectReference(kind: .shortcut, objectID: UUID())
        let replacement = ProjectReference(kind: .shortcut, objectID: UUID())
        let command = ProjectReference(kind: .task, objectID: UUID())
        let a = WorkspaceProject(name: "站点", pinned: true, resources: [original, command], startup: [original])
        let b = a.templateDraft(among: [a])
        var c = a.templateDraft(among: [a, b])
        c.replace(original, with: replacement)
        c.startup.insert(command)
        let (store, file) = try library([a, b, c])
        let bytes = try Data(contentsOf: file)
        let comparison = try XCTUnwrap(ProjectComparison(sourceID: a.id, in: store, catalog: []))
        XCTAssertEqual(comparison.count(.shared), 2)
        XCTAssertEqual(comparison.count(.startup), 1)
        XCTAssertEqual(comparison.rows.map(\.b), [.unchecked, .unchecked])
        XCTAssertTrue(comparison.select(c.id, requestID: comparison.id, in: store, catalog: []))
        XCTAssertEqual(comparison.rows.map(\.id), [original, command, replacement])
        XCTAssertEqual(comparison.rows.map(\.scope), [.onlyA, .shared, .onlyB])
        XCTAssertEqual(comparison.rows.filter(\.startupDiffers).map(\.id), [command])
        XCTAssertTrue(comparison.select(b.id, requestID: comparison.id, in: store, catalog: []))
        XCTAssertEqual(store.selectedID, a.id)
        XCTAssertEqual(store.projects, [a, b, c])
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(ProjectStore(url: file).projects, [a, b, c])
        XCTAssertNil(store.notice)
        XCTAssertNil(store.launching)
    }

    func testSameNamesAcrossTheLibraryAndOldOrInvalidPickerCallbacks() throws {
        let a = WorkspaceProject(name: "Docs"), b = WorkspaceProject(name: "docs"), c = WorkspaceProject(name: "Docs")
        let (store, _) = try library([b, a, c])
        XCTAssertNil(ProjectComparison(sourceID: a.id, in: store, catalog: []))
        store.selectedID = a.id
        let old = try XCTUnwrap(ProjectComparison(sourceID: a.id, in: store, catalog: []))
        let current = try XCTUnwrap(ProjectComparison(sourceID: a.id, in: store, catalog: []))
        XCTAssertEqual(current.names, [b.id: "docs · 1/3", a.id: "Docs · 2/3", c.id: "Docs · 3/3"])
        XCTAssertEqual(current.alternatives, [b, c])
        XCTAssertFalse(current.select(c.id, requestID: old.id, in: store, catalog: []))
        XCTAssertFalse(current.select(a.id, requestID: current.id, in: store, catalog: []))
        XCTAssertFalse(current.select(UUID(), requestID: current.id, in: store, catalog: []))
        XCTAssertEqual(current.target, b)
        XCTAssertTrue(current.select(c.id, requestID: current.id, in: store, catalog: []))
        XCTAssertEqual(current.target, c)
        XCTAssertEqual(store.selectedID, a.id)
    }

    func testOnlyMissingAndUnavailableShortcutsWarnAndNoTargetDetailsAreIncluded() throws {
        let task = RunnerTask(name: "预览", command: "private-command", workingDirectoryPath: "/fixture/private",
                              launchMode: .temporary, environment: [])
        let another = RunnerTask(name: "预览", command: "other-command", workingDirectoryPath: "/fixture/other",
                                 launchMode: .temporary, environment: [])
        let folder = UUID(), chat = UUID()
        let catalog: [ProjectResource] = [
            .command(task, group: "private-group", state: .failed),
            .command(another, group: "other-group", state: .running),
            .sync(FileSyncTask(name: "同步", serverID: UUID()), server: "private-server", active: false, awaitingTrust: true, hasIssue: true),
            .init(id: .init(kind: .conversation, objectID: chat), entry: .init(id: .conversation(chat), title: "审批", subtitle: "private-chat"),
                  status: .init(text: "等待确认", severity: .pending), problem: true),
            .init(id: .init(kind: .shortcut, objectID: folder), entry: .init(id: .shortcut(folder, .directory), title: "资料", subtitle: "/fixture/private"), problem: true)
        ]
        let a = WorkspaceProject(name: "甲", resources: catalog.map(\.id))
        let (store, _) = try library([a, WorkspaceProject(name: "乙")])
        let comparison = try XCTUnwrap(ProjectComparison(sourceID: a.id, in: store, catalog: catalog))
        XCTAssertEqual(comparison.rows.map(\.warning), [nil, nil, nil, nil, "需重新定位"])
        XCTAssertEqual(comparison.rows.map(\.qualifier), ["1/2", "2/2", nil, nil, nil])
        XCTAssertEqual(comparison.rows.map(\.title), ["预览", "预览", "同步", "审批", "资料"])
        let displayed = String(reflecting: comparison.rows)
        XCTAssertFalse(displayed.contains("private"))
        XCTAssertFalse(displayed.contains("/fixture/"))
        var updated = catalog
        updated[0] = .command(task, group: nil, state: .stopped)
        XCTAssertTrue(comparison.isCurrent(in: store, catalog: updated))
        updated[4].problem = false
        XCTAssertFalse(comparison.isCurrent(in: store, catalog: updated))
        updated[0].entry = WorkspaceEntry(id: .task(task.id), title: "新名称", subtitle: "")
        updated[4] = catalog[4]
        XCTAssertFalse(comparison.isCurrent(in: store, catalog: updated))
        XCTAssertFalse(comparison.isCurrent(in: store, catalog: Array(catalog.dropFirst())))
    }

    func testChangedSelectionNamesAssociationsStartupAndRemovalInvalidateAnOpenComparison() throws {
        let ref = ProjectReference(kind: .task, objectID: UUID())
        let a = WorkspaceProject(name: "甲", resources: [ref]), b = WorkspaceProject(name: "乙", resources: [ref])
        let (store, _) = try library([a, b])
        let comparison = try XCTUnwrap(ProjectComparison(sourceID: a.id, in: store, catalog: []))
        store.selectedID = b.id
        XCTAssertFalse(comparison.isCurrent(in: store, catalog: []))
        for variant in [WorkspaceProject(id: b.id, name: "丙", resources: [ref]), WorkspaceProject(id: b.id, name: b.name),
                        WorkspaceProject(id: b.id, name: b.name, resources: [ref], startup: [ref])] {
            try store.save(variant)
            store.selectedID = a.id
            XCTAssertFalse(comparison.isCurrent(in: store, catalog: []))
            XCTAssertFalse(comparison.select(b.id, requestID: comparison.id, in: store, catalog: []))
        }
        try store.remove(b.id)
        XCTAssertFalse(comparison.isCurrent(in: store, catalog: []))
        let remaining = try XCTUnwrap(ProjectComparison(sourceID: a.id, in: store, catalog: []))
        try store.remove(a.id)
        XCTAssertFalse(remaining.isCurrent(in: store, catalog: []))
        XCTAssertNil(ProjectComparison(sourceID: a.id, in: store, catalog: []))
    }

    func testSoloProjectBothEmptyAndOneSidedComparisons() throws {
        let a = WorkspaceProject(name: "甲"), b = WorkspaceProject(name: "乙")
        let ref = ProjectReference(kind: .task, objectID: UUID())
        let c = WorkspaceProject(name: "丙", resources: [ref], startup: [ref])
        let (store, _) = try library([a])
        let solo = try XCTUnwrap(ProjectComparison(sourceID: a.id, in: store, catalog: []))
        XCTAssertNil(solo.target)
        XCTAssertTrue(solo.alternatives.isEmpty)
        try store.save(b)
        try store.save(c)
        store.selectedID = a.id
        let both = try XCTUnwrap(ProjectComparison(sourceID: a.id, in: store, catalog: []))
        XCTAssertEqual(both.target, b)
        XCTAssertTrue(ProjectComparison.Filter.allCases.allSatisfy { both.count($0) == 0 })
        XCTAssertTrue(both.select(c.id, requestID: both.id, in: store, catalog: []))
        XCTAssertEqual(both.count(.onlyB), 1)
        XCTAssertEqual(both.count(.startup), 0)
        store.selectedID = c.id
        let reverse = try XCTUnwrap(ProjectComparison(sourceID: c.id, in: store, catalog: []))
        XCTAssertEqual(reverse.count(.onlyA), 1)
        XCTAssertEqual(reverse.count(.startup), 0)
    }

    func testActiveLaunchBlocksOpeningAndSwitchingAndReorderedStartupInvalidatesTheSnapshot() async throws {
        let actions: [ProjectAction] = ["甲", "乙"].map { name in
            .launch(.init(name: name, category: .directory, target: .directory(path: "/fixture/\(name)")))
        }
        let refs = actions.map(\.reference)
        var project = WorkspaceProject(name: "文档", resources: refs, startup: Set(refs))
        let other = WorkspaceProject(name: "参考")
        let (store, _) = try library([project, other])
        let comparison = try XCTUnwrap(ProjectComparison(sourceID: project.id, in: store, catalog: []))
        func resolve(_ ref: ProjectReference) -> ProjectAction? { actions.first { $0.reference == ref } }
        let plan = try ProjectLaunchPlan(project: project, resolve: resolve)
        var simulated: [ProjectReference] = []
        await store.launch(plan, resolve: resolve) { action in
            simulated.append(action.reference)
            XCTAssertNil(ProjectComparison(sourceID: project.id, in: store, catalog: []))
            XCTAssertFalse(comparison.select(other.id, requestID: comparison.id, in: store, catalog: []))
        }
        XCTAssertEqual(simulated, refs)
        XCTAssertTrue(comparison.isCurrent(in: store, catalog: []))
        project.moveStartup(refs[0], by: 1)
        try store.save(project)
        XCTAssertFalse(comparison.isCurrent(in: store, catalog: []))
    }
}
