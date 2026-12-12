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
