import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class WorkspaceOverviewTests: XCTestCase {
    func testToolLibraryIncludesEachDestinationExceptOverviewAndMatchesAliases() {
        let tools = OverviewToolLibrary.matches("")
        XCTAssertEqual(Set(tools), Set(SidebarDestination.allCases).subtracting([.overview]))
        XCTAssertEqual(tools.count, Set(tools).count)
        XCTAssertEqual(OverviewToolLibrary.matches("SFTP"), [.remoteFiles])
        for search in ["Apps", "Launchpad", "应用收藏", "应用程序", "qidongtai", "qdt"] {
            XCTAssertEqual(OverviewToolLibrary.matches(search), [.workspace], search)
        }
        XCTAssertEqual(OverviewToolLibrary.matches("服务器").first, .servers)
        XCTAssertTrue(OverviewToolLibrary.matches("不存在的工具名称").isEmpty)
    }

    func testClearingQueryRestoresTheScreenWhereSearchStarted() {
        var library = OverviewLibraryState(query: "   SFTP ")
        XCTAssertEqual(library.searchTerm, "SFTP")
        XCTAssertTrue(library.isVisible)
        library.query = "  "
        XCTAssertFalse(library.isVisible)
        library = OverviewLibraryState(browsing: true, query: "终端")
        library.query = ""
        XCTAssertTrue(library.isVisible)
    }

    func testOverviewSearchReturnIgnoresEmptyQueryAndOpensMatchingTool() throws {
        let suite = "OverviewSearch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let runnerData = RunnerPersistence(fileURL: folder.appendingPathComponent("runner.json"))
        let serverData = ServerPersistence(fileURL: folder.appendingPathComponent("servers.json"), legacyPersistence: runnerData)
        let overview = WorkspaceOverview(runner: RunnerStore(persistence: runnerData),
                                        servers: ServerManager(persistence: serverData),
                                        sync: FileSyncStore(fileURL: folder.appendingPathComponent("sync.json")))
        @Bindable var route = OverviewTestRoute()
        let shell = AppNavigationShell(selection: $route.selection) { destination in
            if destination == .overview { overview } else { Text(destination.title) }
        }
        let controller = NSHostingController(rootView: shell.defaultAppStorage(defaults))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        defer { window.close() }
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 1280, height: 840))

        func searchField(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        func toolbarSearch() -> NSSearchField? {
            let item = window.toolbar?.items.first { $0.itemIdentifier.rawValue == "overview-search" }
            return item?.view.flatMap { searchField(in: $0) }
        }
        let deadline = Date().addingTimeInterval(2)
        while toolbarSearch()?.delegate == nil, Date() < deadline {
            controller.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let field = try XCTUnwrap(toolbarSearch())
        let delegate = try XCTUnwrap(field.delegate)
        func pressReturn() {
            XCTAssertEqual(delegate.control?(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))), true)
        }
        XCTAssertTrue(field.stringValue.isEmpty)
        pressReturn()
        XCTAssertEqual(route.selection, .overview)
        // Allow SwiftUI to replace the dashboard with results before the next keystroke.
        field.stringValue = "S"
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(toolbarSearch() === field, "Presenting results must preserve the active field editor")
        field.stringValue = "SFTP"
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        pressReturn()
        XCTAssertEqual(route.selection, .remoteFiles)

        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        field.stringValue = "文件"
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        let marked = MarkedSearchEditor()
        XCTAssertEqual(delegate.control?(field, textView: marked, doCommandBy: #selector(NSResponder.moveDown(_:))), false)
        XCTAssertEqual(delegate.control?(field, textView: marked, doCommandBy: #selector(NSResponder.insertNewline(_:))), false)
        XCTAssertEqual(delegate.control?(field, textView: marked, doCommandBy: #selector(NSResponder.cancelOperation(_:))), false)
        // Prefix matches now precede substring matches. Navigate from the first result and back.
        for key in [#selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveDown(_:)),
                    #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveUp(_:))] {
            XCTAssertEqual(delegate.control?(field, textView: NSTextView(), doCommandBy: key), true)
        }
        pressReturn()
        XCTAssertEqual(route.selection, .fileSync)
    }

    func testSearchKeepsSelectionByIdentityAndResetsWhenQueryChanges() {
        var library = OverviewLibraryState(query: "文件")
        let entries = [SidebarDestination.remoteFiles, .fileSync].map(WorkspaceEntry.tool)
        XCTAssertEqual(library.selection(in: entries)?.id, .tool(.remoteFiles))
        XCTAssertTrue(library.move(1, in: entries))
        XCTAssertEqual(library.selection(in: entries.reversed())?.id, .tool(.fileSync))
        XCTAssertNil(library.selection(in: [entries[0]]), "A removed selection should not open another resource.")
        library.query = "远程"
        XCTAssertEqual(library.selection(in: entries)?.id, .tool(.remoteFiles))
        XCTAssertFalse(library.move(1, in: []))
        XCTAssertNil(library.selection(in: []))
    }

    func testResourceSearchUsesNamesOnlyAndReviewsInsteadOfRunning() throws {
        let suite = "OverviewSources.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let runnerData = RunnerPersistence(fileURL: folder.appendingPathComponent("runner.json"))
        let serverData = ServerPersistence(fileURL: folder.appendingPathComponent("servers.json"), legacyPersistence: runnerData)
        let launchData = LaunchpadPersistenceService(fileURL: folder.appending(path: "launchpad.json"))
        let syncURL = folder.appendingPathComponent("sync.json")
        let server = Server(name: "北辰", host: "hidden-address.test", user: "hidden-user", credentialID: UUID())
        let task = RunnerTask(name: "北辰构建", command: "hidden-command", workingDirectoryPath: folder.path,
                              launchMode: .temporary, environment: [])
        let sync = FileSyncTask(name: "站点备份", serverID: server.id, remotePath: "/hidden-remote", log: "同步失败：hidden-log")
        let shortcut = LaunchItem(name: "北辰文档", category: .directory, target: .directory(path: "/hidden-path"))
        try runnerData.save(RunnerLibrary(tasks: [task]))
        try serverData.save(ServerLibrary(servers: [server]))
        try launchData.save(LaunchpadLibrary(items: [shortcut]))
        try JSONEncoder().encode([sync]).write(to: syncURL)
        let sources = WorkspaceSources(runner: RunnerStore(persistence: runnerData), servers: ServerManager(persistence: serverData),
                                       sync: FileSyncStore(fileURL: syncURL), launchpad: LaunchpadRepository(persistence: launchData),
                                       remote: RemoteFileWorkspace(defaults: defaults, recoveryDirectory: folder))
        let results = sources.search("北辰", from: .overview)
        XCTAssertEqual(results.map(\.id), [.server(server.id), .task(task.id), .shortcut(shortcut.id, .directory), .sync(sync.id)])
        XCTAssertEqual(sources.search("北辰", from: .workspace).first?.id, .shortcut(shortcut.id, .directory))
        XCTAssertEqual(sources.search("北辰 备份", from: .overview).map(\.id), [.sync(sync.id)])
        XCTAssertTrue(sources.search("hidden-", from: .overview).isEmpty)
        XCTAssertTrue(sources.search("   ", from: .overview).isEmpty)
        var recent = WorkspaceRecentResources()
        recent.record(.server(server.id))
        recent.record(.shortcut(shortcut.id, .directory))
        defaults.set(recent.rawValue, forKey: WorkspaceRecentResources.storageKey)
        defaults.set("terminal,fileSync", forKey: PinnedTools.storageKey)
        let menu = WorkspaceMenuSnapshot(sources, defaults: defaults)
        XCTAssertEqual(menu.favorites.map(\.id), [.tool(.terminal), .tool(.fileSync)])
        XCTAssertEqual(menu.pending.map(\.id), [.sync(sync.id)])
        XCTAssertTrue(sources.isPending(.sync(sync.id)))
        XCTAssertTrue(menu.running.isEmpty)
        XCTAssertEqual(menu.recent.map(\.id), [.shortcut(shortcut.id, .directory), .server(server.id)])
        XCTAssertFalse((menu.pending + menu.recent).contains { ($0.title + $0.subtitle).contains("hidden-") })
        for entry in results {
            let route = sources.route(to: entry.id)
            XCTAssertEqual(route.destination, entry.id.page)
            route.perform?()
        }
        XCTAssertEqual(sources.servers.requestedServerReview, server.id)
        XCTAssertEqual(sources.runner.requestedLogTaskID, task.id)
        XCTAssertEqual(sources.runner.runningCount, 0)
        XCTAssertEqual(sources.sync.requestedReview, .init(id: sync.id, retry: false))
        XCTAssertTrue(sources.sync.running.isEmpty)
        XCTAssertEqual(sources.launchpad.requestedReview, shortcut.id)
        sources.runner.requestedLogTaskID = nil
        sources.route(to: .task(UUID())).perform?()
        XCTAssertNil(sources.runner.requestedLogTaskID)
    }

    func testActivityDeduplicatesByKindAndIdentityAndDropsResolvedWork() {
        let task = RunnerTask(name: "站点", command: ":", workingDirectoryPath: "/tmp", launchMode: .temporary, environment: [])
        let sync = FileSyncTask(id: task.id, name: "站点", serverID: UUID(), log: "同步失败：没有读取权限")
        let failed = RunnerTaskSnapshot(id: task.id, state: .failed)
        let issues = WorkspaceActivity.failures(tasks: [task], snapshots: [task.id: failed], sync: [sync], running: [])
        XCTAssertEqual(WorkspaceActivity.distinct(issues + issues).map(\.id), [.sync(task.id), .task(task.id)])
        let stopped = RunnerTaskSnapshot(id: task.id, state: .stopped)
        XCTAssertTrue(WorkspaceActivity.failures(tasks: [task], snapshots: [task.id: stopped], sync: [sync], running: [sync.id]).isEmpty)
        var row = FileTransfer(id: UUID(), direction: .download, source: "source", destination: "file", filename: "资源",
                               totalBytes: 1024, transferredBytes: 0, bytesPerSecond: 0, state: .paused)
        XCTAssertTrue(WorkspaceActivity.transfers([row]).isEmpty)
        row.awaitingConnection = true
        XCTAssertEqual(WorkspaceActivity.transfers([row]).map(\.id), [.transfer(row.id)])
        row.awaitingConnection = false
        row.state = .failed
        XCTAssertEqual(WorkspaceActivity.transfers([row]).first?.subtitle, "传输失败")
        row.state = .completed
        XCTAssertTrue(WorkspaceActivity.transfers([row]).isEmpty)
    }

    func testFirstLaunchOffersToolsWithoutInventingUsage() {
        let recent = RecentTools()
        let shortcuts = OverviewShortcuts(recent: recent, pins: PinnedTools(), showFavorites: false)
        XCTAssertEqual(shortcuts.title, "常用工具")
        XCTAssertEqual(Set(shortcuts.items).count, 6)
        XCTAssertTrue(shortcuts.items.allSatisfy { $0.section != nil })
        XCTAssertTrue(recent.destinations.isEmpty)
    }

    func testShortcutModesRespectOrderAndDoNotMixHistoryWithPins() {
        let recent = RecentTools(rawValue: "remoteFiles,terminal")
        var pins = PinnedTools()
        pins.toggle(.overview)
        XCTAssertTrue(OverviewShortcuts(recent: recent, pins: pins, showFavorites: true).items.isEmpty)
        pins = PinnedTools(rawValue: "runner,servers,hotspot,portManager,archiveCleaner,appLanguage,appRepair")
        XCTAssertEqual(OverviewShortcuts(recent: recent, pins: pins, showFavorites: true).items,
                       [.runner, .servers, .hotspot, .portManager, .archiveCleaner, .appLanguage])
        pins.toggle(.runner)
        XCTAssertEqual(OverviewShortcuts(recent: recent, pins: pins, showFavorites: true).items.last, .appRepair)
        let partial = OverviewShortcuts(recent: recent, pins: pins, showFavorites: false)
        XCTAssertEqual(partial.title, "快捷工具")
        XCTAssertEqual(partial.items, [.remoteFiles, .terminal, .hotspot, .portManager, .developer, .archiveCleaner])
        XCTAssertEqual(recent.destinations, [.remoteFiles, .terminal])
        let full = RecentTools(rawValue: "terminal,runner,environmentVariables,appLanguage,servers,autoArchive")
        let history = OverviewShortcuts(recent: full, pins: pins, showFavorites: false)
        XCTAssertEqual(history.title, "最近使用")
        XCTAssertEqual(history.items, full.destinations)
    }

    func testHistoryKeepsForwardRouteUntilANewDestinationIsChosen() {
        var history = WorkspaceHistory()
        XCTAssertNil(history.move(.back))
        history.visit(from: .overview, to: .terminal)
        history.visit(from: .terminal, to: .workspace)
        XCTAssertEqual(history.move(.back), .terminal)
        history.visit(from: .workspace, to: .terminal)
        XCTAssertEqual(history.move(.back), .overview)
        history.visit(from: .terminal, to: .overview)
        XCTAssertNil(history.move(.back))
        XCTAssertEqual(history.move(.forward), .terminal)
        history.visit(from: .overview, to: .terminal)
        XCTAssertEqual(history.destination(.forward), .workspace)
        history.visit(from: .terminal, to: .runner)
        XCTAssertNil(history.destination(.forward))
        XCTAssertEqual(history.move(.back), .terminal)
    }

    func testCardsStaySideBySideAtSupportedWindowSizesAndStackInNarrowDetail() {
        for size in [CGSize(width: 960, height: 568), CGSize(width: 700, height: 568),
                     CGSize(width: 1050, height: 788), CGSize(width: 1370, height: 948)] {
            let layout = OverviewLayout(size: size)
            XCTAssertFalse(layout.stacksCards)
            XCTAssertGreaterThanOrEqual(layout.panelContentHeight, 4 * AppTokens.minRowHeight)
            XCTAssertGreaterThanOrEqual(layout.heroHeight, min(size.width - 40, AppTokens.browserWidth) * 0.19)
        }
        XCTAssertTrue(OverviewLayout(size: CGSize(width: 600, height: 568)).stacksCards)
        for width in [CGFloat(770), 960, 1280] {
            let compact = OverviewLayout(size: CGSize(width: width, height: 568), hasActivity: true)
            XCTAssertGreaterThanOrEqual(compact.panelContentHeight, 4 * AppTokens.minRowHeight)
            XCTAssertLessThanOrEqual(compact.heroHeight + compact.panelContentHeight + 208 + 44, 568)
        }
    }

    func testRunningSummaryCountsOnlyRunningRowsAndKeepsTheirDisplayOrder() {
        let states: [RunnerTaskState] = [.paused, .running, .failed, .starting, .stopped, .running]
        let commands = states.indices.map { index in
            RunnerTask(name: "任务 \(index)", command: ":", workingDirectoryPath: "/tmp", launchMode: .temporary, environment: [])
        }
        let snapshots = Dictionary(uniqueKeysWithValues: zip(commands, states).map { command, state in
            (command.id, RunnerTaskSnapshot(id: command.id, state: state))
        })
        let sync = [FileSyncTask(name: "等待中", serverID: UUID()), FileSyncTask(name: "站点", serverID: UUID())]
        let running = OverviewRunningTasks(tasks: commands, snapshots: snapshots, sync: sync, running: [sync[1].id, UUID()])
        XCTAssertEqual(running.commands.map(\.id), [commands[1].id, commands[5].id])
        XCTAssertEqual(running.syncs.map(\.id), [sync[1].id])
        XCTAssertEqual(running.count, 3)
        XCTAssertEqual(OverviewRunningTasks(tasks: commands, snapshots: [:], sync: sync, running: []).count, 0)
    }

    func testOnlyInactiveTasksOfferLaunch() {
        XCTAssertTrue(RunnerTaskState.running.isActive)
        XCTAssertTrue(RunnerTaskState.starting.isActive)
        XCTAssertTrue(RunnerTaskState.paused.isActive)
        XCTAssertFalse(RunnerTaskState.failed.isActive)
        XCTAssertFalse(RunnerTaskState.stopped.isActive)
    }

    func testOverviewPrioritizesFavoritesAndPreservesUnderlyingOrder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let runnerData = RunnerPersistence(fileURL: folder.appendingPathComponent("runner.json"))
        let serverData = ServerPersistence(fileURL: folder.appendingPathComponent("servers.json"), legacyPersistence: runnerData)
        let tasks = (0..<6).map { i in
            RunnerTask(name: "Task \(i)", command: ":", workingDirectoryPath: folder.path,
                       launchMode: .temporary, environment: [], isFavorite: i >= 4)
        }
        let servers = (0..<4).map { i in
            Server(name: "Server \(i)", host: "example.test", user: "demo", credentialID: UUID())
        }
        try runnerData.save(RunnerLibrary(tasks: tasks))
        try serverData.save(ServerLibrary(servers: servers, favoriteServerIDs: [servers[3].id]))
        let runner = RunnerStore(persistence: runnerData)
        let manager = ServerManager(persistence: serverData)
        XCTAssertEqual(runner.overviewTasks.map(\.id), [4, 5, 0, 1].map { tasks[$0].id })
        XCTAssertEqual(manager.overviewServers.map(\.id), [servers[3].id, servers[0].id])
        XCTAssertEqual(runner.tasks.map(\.id), tasks.map(\.id))
        XCTAssertEqual(manager.servers.map(\.id), servers.map(\.id))
    }
}

@Observable
private final class OverviewTestRoute {
    var selection: SidebarDestination = .overview
}

private final class MarkedSearchEditor: NSTextView {
    override func hasMarkedText() -> Bool { true }
}
