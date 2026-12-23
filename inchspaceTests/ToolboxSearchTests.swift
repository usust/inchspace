import XCTest
@testable import inchspace

@MainActor
final class ToolboxSearchTests: XCTestCase {
    private let index = WorkspaceSearchIndex()
    private var catalog: [WorkspaceEntry] { OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries }

    func testBothSearchFieldsOpenMatchingModesWithoutDuplicatingTheParent() {
        let queries: [(DeveloperToolbox.Mode, [String])] = [
            (.json, ["JSON", "json 格式化", "JSON校验"]),
            (.url, ["URL 编码", "url", "url解码", "百分号", "网址参数", "网址参数核对", "核对网址参数", "网址参数对比",
                    "URL参数", "url 参数", "查询参数", "工具箱 URL query", "Query String", "query parameters", "URLSearchParams",
                    "URL 编码与网址参数核对"]),
            (.time, ["时间戳", " ISO   8601 ", "iso8601", "Unix 毫秒", "跨时区排期", "时区换算", "世界时间", "夏令时", "DST", "IANA", "time zone", "timezone"]),
            (.cron, ["Cron 预览", "cron预览", "CrOn", "crontab", "Cron表达式", "Cron 表达式", "定时表达式", "触发时间预览", "Cron触发时间预览", "定时任务预览", "工具箱 cron schedule"]),
            (.comparison, ["文本对比", "DiFF", "文本 差异", "开发工具箱 compare"]),
            (.table, ["表格转 JSON", "表格转json", "csv", "TSV", "CSV 转 JSON", "制表符"]),
            (.lists, ["列表运算", "合并去重", "交集", "差集", "union"])
        ]
        for (mode, terms) in queries {
            for term in terms {
                let results = index.matches(term, entries: catalog, kind: .tool)
                XCTAssertEqual(results.first?.id, .toolboxMode(mode), term)
                XCTAssertEqual(results.first?.subtitle, SidebarDestination.toolbox.title, term)
                XCTAssertFalse(results.contains { $0.id == .tool(.toolbox) }, term)
                let settings = SettingsSearchEntry.matches(term)
                XCTAssertEqual(SettingsSearchSelection().selected(in: settings)?.target, .toolboxMode(mode), term)
                XCTAssertEqual(Set(settings.map(\.id)).count, settings.count, term)
            }
        }
    }

    func testParameterSearchOnlySelectsURLModeAndPreservesItsExistingConversion() async throws {
        let model = DeveloperToolbox()
        let sources = try makeSearchSources(toolbox: model)
        model.input = "[12]"
        let entry = try XCTUnwrap(SettingsSearchEntry.matches("网址参数核对").first)
        XCTAssertTrue(entry.hint?.contains("核对网址参数") == true)
        XCTAssertEqual(index.matches("网址参数核对", entries: catalog).first?.title, entry.title)
        XCTAssertTrue(entry.title.contains("网址参数核对"))
        let route = sources.route(to: try XCTUnwrap(entry.target))
        XCTAssertEqual(route.target, .tool(.toolbox))
        XCTAssertEqual(model.mode, .json)
        route.perform?()
        XCTAssertEqual(model.mode, .url)
        XCTAssertTrue(model.input.isEmpty)
        model.input = "custom-draft%26x%3Dy"
        await model.run(.decode).value
        let editor = model.editorID
        route.perform?()
        XCTAssertEqual(model.editorID, editor)
        XCTAssertEqual(model.input, "custom-draft%26x%3Dy")
        XCTAssertEqual(model.result, "custom-draft&x=y")
        XCTAssertTrue(sources.search("custom-draft", from: .overview).isEmpty)
        XCTAssertTrue(SettingsSearchEntry.matches("custom-draft").isEmpty)
        XCTAssertEqual(model.json, "[12]")
    }

    func testCronRouteKeepsPrivateDraftsAndInvalidatesWorkOnlyWhenLeaving() async throws {
        let model = DeveloperToolbox()
        let sources = try makeSearchSources(toolbox: model)
        model.input = "[123]"
        let jsonEditor = model.editorBinding
        let cron = sources.route(to: try XCTUnwrap(SettingsSearchEntry.matches("crontab").first?.target))
        XCTAssertEqual(cron.target, .tool(.toolbox))
        XCTAssertEqual(model.mode, .json)
        cron.perform?()
        XCTAssertEqual(model.mode, .cron)
        XCTAssertFalse(model.mode.hasSingleTextInput)
        XCTAssertNil(model.cron.output)
        model.cron.setZone(.utc, revision: model.cron.revision)
        model.cron.dayBinding.wrappedValue = "2026-01-12"
        model.cron.timeBinding.wrappedValue = "09:17"
        let expression = "17 9 * * 1-5"
        model.cron.expressionBinding.wrappedValue = expression
        jsonEditor.wrappedValue = "old update"
        model.paste("not a Cron rule")
        model.clearInput()
        XCTAssertEqual(model.cron.expression, expression)
        XCTAssertEqual(model.json, "[123]")
        XCTAssertTrue(model.input.isEmpty)
        XCTAssertTrue(sources.search(expression, from: .overview).isEmpty)
        XCTAssertTrue(SettingsSearchEntry.matches(expression).isEmpty)

        let preview = try XCTUnwrap(model.cron.preview())
        let editor = model.cron.editorID
        cron.perform?()
        await preview.value
        XCTAssertFalse(preview.isCancelled)
        XCTAssertEqual(model.cron.output?.rows.first, "2026-01-13 周二 09:17 UTC+00:00")
        cron.perform?()
        XCTAssertEqual(model.cron.editorID, editor)
        XCTAssertNotNil(model.cron.output)
        let oldEditor = model.cron.expressionBinding
        model.mode = .time
        XCTAssertNil(model.cron.output)
        XCTAssertNotNil(model.date)
        model.isoTime = "unconverted date"
        cron.perform?()
        oldEditor.wrappedValue = "stale update"
        XCTAssertEqual(model.cron.expression, expression)
        XCTAssertNil(model.cron.output)
        let pending = try XCTUnwrap(model.cron.preview())
        model.mode = .json
        await pending.value
        XCTAssertTrue(pending.isCancelled)
        XCTAssertNil(model.cron.output)
        XCTAssertEqual(model.input, "[123]")
        XCTAssertEqual(model.isoTime, "unconverted date")
        XCTAssertEqual(model.cron.expression, expression)
    }

    func testGenericQueriesAndLocalSearchDoNotExpandTheToolbox() {
        XCTAssertEqual(OverviewToolLibrary.toolEntries.filter { $0.id.page == .toolbox }.map(\.id), [.tool(.toolbox)])
        XCTAssertTrue(index.matches(" \n", entries: catalog).isEmpty)
        for term in ["开发工具箱", "工具箱", "工具", "开发"] {
            let results = index.matches(term, entries: catalog).filter { $0.id.page == .toolbox }
            XCTAssertEqual(results.map(\.id), [.tool(.toolbox)], term)
            XCTAssertEqual(SettingsSearchEntry.matches(term).filter { $0.page == .toolbox }.compactMap(\.target), [.tool(.toolbox)], term)
        }
        XCTAssertTrue(LaunchpadLibrary(items: []).searchEntries(matching: ["CSV"]).isEmpty)
        XCTAssertTrue(index.matches("CSV", entries: catalog, kind: .project).isEmpty)
        XCTAssertEqual(index.matches("CSV", entries: OverviewToolLibrary.toolEntries).first?.id, .tool(.toolbox))
    }

    func testResourceNameWinsOverAliasButExactToolNameWinsOverLocalResource() {
        let task = WorkspaceEntry(id: .task(UUID()), title: "CSV", subtitle: "命令任务")
        let shortcut = WorkspaceEntry(id: .shortcut(UUID(), .directory), title: "JSON", subtitle: "目录")
        let entries = catalog + [task, shortcut]
        XCTAssertEqual(index.matches("csv", entries: entries).map(\.id), [task.id, .toolboxMode(.table)])
        XCTAssertEqual(index.matches("csv", entries: entries, kind: .tool).map(\.id), [.toolboxMode(.table)])
        XCTAssertEqual(index.matches("json", entries: entries, from: .workspace, recent: [shortcut.id]).first?.id, .toolboxMode(.json))
        var selection = OverviewLibraryState(query: "JSON")
        let hits = index.matches(selection.query, entries: catalog)
        XCTAssertEqual(selection.selection(in: hits)?.id, .toolboxMode(.json))
        XCTAssertTrue(selection.move(1, in: hits))
        XCTAssertEqual(selection.selection(in: hits)?.id, .toolboxMode(.table))
        var settings = SettingsSearchSelection()
        let options = SettingsSearchEntry.matches("JSON")
        XCTAssertTrue(settings.move(1, in: options))
        XCTAssertEqual(settings.selected(in: options)?.target, .toolboxMode(.table))
    }

    func testSearchEntriesCannotBeRememberedOrKeepWindowDraftsAlive() throws {
        var recent = WorkspaceRecentResources()
        let project = WorkspaceEntry.Target.project(UUID())
        recent.record(project)
        for entry in WorkspaceEntry.toolboxEntries {
            XCTAssertEqual(entry.id.page, .toolbox)
            XCTAssertEqual(entry.id.kind, .tool)
            XCTAssertFalse(entry.id.canRemember)
            recent.record(entry.id)
        }
        XCTAssertEqual(recent.targets, [project])
        let items = [project] + WorkspaceEntry.toolboxEntries.map(\.id)
        let saved = try JSONEncoder().encode(items)
        XCTAssertEqual(WorkspaceRecentResources(rawValue: String(decoding: saved, as: UTF8.self)), recent)
        var model: DeveloperToolbox? = DeveloperToolbox()
        model?.input = "private-draft"
        let sources = try makeSearchSources(toolbox: XCTUnwrap(model))
        let route = sources.route(to: .toolboxMode(.lists))
        XCTAssertTrue(sources.search("private-draft", from: .overview).isEmpty)
        XCTAssertFalse(sources.resources.contains { $0.id.page == .toolbox })
        XCTAssertEqual(route.isStillValid?(), true)
        model = nil
        XCTAssertNil(sources.toolbox)
        XCTAssertEqual(route.isStillValid?(), false)
        XCTAssertEqual(sources.search("CSV", from: .overview).first?.id, .tool(.toolbox))
    }

    func testOnlyPerformChangesModeAndKeepsHistoryAtPageLevel() async throws {
        let model = DeveloperToolbox()
        let sources = try makeSearchSources(toolbox: model)
        model.input = "[123]"
        model.tableFormat = .tsv
        model.firstRowAsKeys = false
        let table = sources.route(to: try XCTUnwrap(SettingsSearchEntry.matches("CSV").first?.target))
        let validate = model.run(.validate)
        XCTAssertEqual(model.mode, .json)
        XCTAssertTrue(model.processing)
        XCTAssertEqual(table.target, .tool(.toolbox))
        XCTAssertEqual(table.destination, .toolbox)
        table.perform?()
        await validate.value
        XCTAssertTrue(validate.isCancelled)
        XCTAssertEqual(model.mode, .table)
        XCTAssertEqual(model.json, "[123]")
        XCTAssertTrue(model.input.isEmpty)
        XCTAssertNil(model.status)
        XCTAssertEqual(model.tableFormat, .tsv)
        XCTAssertFalse(model.firstRowAsKeys)
        model.input = "x\ty"
        let editor = model.editorID
        let conversion = model.convertTable()
        table.perform?()
        XCTAssertTrue(model.processing)
        await conversion.value
        let result = model.result
        XCTAssertFalse(result.isEmpty)
        table.perform?()
        XCTAssertEqual(model.editorID, editor)
        XCTAssertEqual(model.result, result)

        var history = WorkspaceHistory()
        history.visit(from: .overview, target: try XCTUnwrap(table.target))
        for mode in DeveloperToolbox.Mode.allCases {
            let route = sources.route(to: .toolboxMode(mode))
            history.visit(from: .toolbox, target: try XCTUnwrap(route.target))
            route.perform?()
            XCTAssertEqual(model.mode, mode)
        }
        XCTAssertEqual(history.move(.back), .overview)
        XCTAssertEqual(history.move(.forward), .toolbox)
        XCTAssertNil(history.move(.forward))
        table.perform?()
        XCTAssertEqual(model.input, "x\ty")
        XCTAssertTrue(model.result.isEmpty)
    }
}

@MainActor
extension XCTestCase {
    func makeSearchSources(toolbox: DeveloperToolbox) throws -> WorkspaceSources {
        let suite = "ToolboxSearch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let runner = RunnerPersistence(fileURL: folder.appendingPathComponent("runner.json"))
        let servers = ServerPersistence(fileURL: folder.appendingPathComponent("servers.json"), legacyPersistence: runner)
        let launchpad = LaunchpadPersistenceService(fileURL: folder.appendingPathComponent("launchpad.json"))
        return WorkspaceSources(runner: RunnerStore(persistence: runner), servers: ServerManager(persistence: servers),
                                sync: FileSyncStore(fileURL: folder.appendingPathComponent("sync.json")),
                                launchpad: LaunchpadRepository(persistence: launchpad),
                                remote: RemoteFileWorkspace(defaults: defaults, recoveryDirectory: folder), toolbox: toolbox)
    }
}
