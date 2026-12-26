import XCTest
@testable import inchspace

@MainActor
final class ProjectAndToolboxTests: XCTestCase {
    private func storage() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appending(path: "projects.json")
    }

    func testPersistentReferencesAndIndependentConsentOnRebind() throws {
        let url = try storage(), store = ProjectStore(url: url)
        let one = ProjectReference(kind: .task, objectID: UUID()), two = ProjectReference(kind: .task, objectID: UUID())
        var project = WorkspaceProject(name: "  门户  ", pinned: true, resources: [one], startup: [one])
        try store.save(project)
        XCTAssertEqual(ProjectStore(url: url).projects.first?.name, "门户")
        project.replace(one, with: two)
        XCTAssertEqual(project.resources, [two])
        XCTAssertTrue(project.startup.isEmpty)
        try store.save(project)
        let loaded = try XCTUnwrap(ProjectStore(url: url).projects.first)
        XCTAssertEqual(loaded.resources, [two])
        XCTAssertTrue(loaded.pinned)
        XCTAssertThrowsError(try store.save(.init(name: " ")))
        let server = ProjectReference(kind: .server, objectID: UUID())
        XCTAssertThrowsError(try store.save(.init(name: "invalid", resources: [server], startup: [server])))
        try store.remove(project.id)
        XCTAssertTrue(ProjectStore(url: url).projects.isEmpty)
    }

    func testCorruptProjectStoreCannotBeOverwritten() throws {
        let url = try storage(), bytes = Data("[".utf8)
        try bytes.write(to: url)
        let store = ProjectStore(url: url)
        XCTAssertTrue(store.loadFailed)
        XCTAssertEqual(store.noticeSeverity, .error)
        XCTAssertThrowsError(try store.save(.init(name: "new")))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testLegacyProjectsAndDockerNamesRoundTripWithoutRuntimeState() throws {
        let url = try storage(), id = UUID()
        let old = #"[{"id":"\#(id)","name":"API","resources":[],"startup":[],"pinned":false}]"#
        try Data(old.utf8).write(to: url)
        let store = ProjectStore(url: url)
        var project = try XCTUnwrap(store.projects.first)
        XCTAssertEqual(project, WorkspaceProject(id: id, name: "API"))
        for names in [["--all"], ["db", "db"], ["db cache"]] {
            project.dockerContainers = names
            XCTAssertThrowsError(try store.save(project))
        }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), old)
        project.dockerContainers = ["dev-redis", "database_1"]
        try store.save(project)
        XCTAssertEqual(ProjectStore(url: url).projects, [project])
        XCTAssertFalse(project.templateDraft(among: store.projects).hasStartup)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertEqual(Set(rows[0].keys), ["id", "name", "resources", "startup", "pinned", "dockerContainers"])
        XCTAssertEqual(rows[0]["dockerContainers"] as? [String], project.dockerContainers)
        for query in ["Docker", "容器", "停止项目"] { XCTAssertTrue(SidebarDestination.projects.matches(query)) }
    }

    func testProjectRechecksActionsAndStopsOnChange() async throws {
        let url = try storage(), store = ProjectStore(url: url)
        let a = ProjectReference(kind: .shortcut, objectID: UUID()), b = ProjectReference(kind: .task, objectID: UUID())
        let project = WorkspaceProject(name: "Demo", resources: [a, b], startup: [a, b])
        try store.save(project)
        let app = LaunchItem(id: a.objectID, name: "docs", category: .directory, target: .directory(path: "/example"))
        let task = RunnerTask(id: b.objectID, name: "preview", command: "dummy command", workingDirectoryPath: "/test",
                              launchMode: .temporary, environment: [])
        var actions: [ProjectReference: ProjectAction] = [a: .launch(app), b: .run(task)]
        XCTAssertThrowsError(try ProjectLaunchPlan(project: project) { _ in nil })
        let preview = try ProjectLaunchPlan(project: project) { actions[$0] }
        var started: [ProjectAction] = []
        await store.launch(preview, resolve: { actions[$0] }) { action in
            started.append(action)
            actions.removeValue(forKey: b)
        }
        XCTAssertEqual(started, [.launch(app)])
        XCTAssertTrue(store.notice?.contains("1/2") == true)
        XCTAssertEqual(store.noticeSeverity, .warning)
        XCTAssertNil(store.launching)
        await store.launch(preview, resolve: { actions[$0] }) { _ in XCTFail("stale start") }
        let bytes = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(bytes.contains("dummy command"))
        XCTAssertFalse(bytes.contains("/example"))
    }

    func testToolboxUtilitiesCanBeFoundInToolAndSettingsSearch() {
        let index = WorkspaceSearchIndex()
        let catalog = SidebarDestination.allCases.map(WorkspaceEntry.tool)
        for query in ["文本对比", "文本 差异", "diff", "COMPARE", "CSV", "TSV", "表格转 JSON", "制表符",
                      "列表运算", "列表去重", "交集", "差集", "并集", "ISO 8601", "iso8601", "毫秒", "时区"] {
            XCTAssertTrue(SidebarDestination.toolbox.matches(query), query)
            XCTAssertTrue(index.matches(query, entries: catalog, from: .overview).contains { $0.id == .tool(.toolbox) }, query)
            XCTAssertTrue(SettingsSearchEntry.matches(query).contains { $0.page == .toolbox }, query)
        }
    }

    func testJSONFormatPreservesEscapesAndNumberSpelling() throws {
        let raw = #"{"large":123456789012345678901,"s":"quote\" [a] ,","list":[1e-7,true,false,{}]}"#
        let pretty = try DeveloperToolbox.formatJSON(raw, pretty: true)
        XCTAssertTrue(pretty.contains("\n  \"large\""))
        XCTAssertEqual(try DeveloperToolbox.formatJSON(pretty, pretty: false), raw)
        XCTAssertEqual(try DeveloperToolbox.formatJSON(" null ", pretty: true), "null")
        XCTAssertThrowsError(try DeveloperToolbox.formatJSON("[1,]", pretty: false))
        XCTAssertThrowsError(try DeveloperToolbox.formatJSON("{", pretty: false))
    }

    func testURLAndTimeConversion() throws {
        let raw = "飞 +?/&=#%"
        let escaped = try DeveloperToolbox.convertURL(raw, encode: true)
        XCTAssertTrue(escaped.hasSuffix("%20%2B%3F%2F%26%3D%23%25"))
        XCTAssertEqual(try DeveloperToolbox.convertURL(escaped, encode: false), raw)
        XCTAssertThrowsError(try DeveloperToolbox.convertURL("%F", encode: false))
        XCTAssertEqual(try DeveloperToolbox.parseTime("-1234", milliseconds: true), try DeveloperToolbox.parseTime("-1.234", milliseconds: false))
        XCTAssertThrowsError(try DeveloperToolbox.parseTime("NaN", milliseconds: true))
        XCTAssertThrowsError(try DeveloperToolbox.parseTime("1e60", milliseconds: false))
    }
}
