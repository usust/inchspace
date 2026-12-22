import XCTest
@testable import inchspace

@MainActor
final class WorkspaceNavigationTests: XCTestCase {
    func testAmbiguousShortcutsUseOnlyShortParentSuffixOrSafeWebsiteHostBeforeNumbering() {
        let folders = ["东区/资料", "西区/资料", "北区"].map {
            LaunchItem(name: "发布文档", category: .directory, target: .directory(path: "/Users/private-name/company/\($0)/docs"))
        }
        let websites = ["docs.test/a", "help.test/b", "help.test/c"].map {
            LaunchItem(name: "站点", category: .website, target: .website(url: "https://private-name:secret@\($0)?query=hidden#value"))
        }
        let library = LaunchpadLibrary(items: folders + websites)
        let rows = WorkspaceEntry.distinguished(library.searchCatalog).map(\.subtitle)
        XCTAssertEqual(Array(rows.prefix(3)), ["目录 · 东区/资料", "目录 · 西区/资料", "目录 · 北区"])
        XCTAssertEqual(Array(rows.suffix(3)), ["网站 · docs.test", "网站 · help.test · 同名 1/2", "网站 · help.test · 同名 2/2"])
        XCTAssertTrue(library.searchEntries(matching: ["secret"]).isEmpty)
        XCTAssertFalse(WorkspaceSearchKind.global.contains(.conversation))
    }

    func testHistoryRestoresObjectsOnSamePageAndSkipsExpiredOrClosedTargets() {
        var history = WorkspaceHistory()
        let first = WorkspaceEntry.Target.task(UUID()), second = WorkspaceEntry.Target.task(UUID())
        let deleted = WorkspaceEntry.Target.project(UUID())
        history.visit(from: .overview, target: first)
        history.visit(from: .overview, to: .runner)
        history.visit(from: .runner, target: deleted)
        history.visit(from: .projects, target: second)
        XCTAssertEqual(history.moveTarget(.back) { $0 != deleted }, first)
        XCTAssertEqual(history.moveTarget(.forward) { $0 != deleted }, second)
        history.remove(.runner, selecting: .overview)
        XCTAssertNil(history.moveTarget(.back) { $0 != deleted })
    }

    func testOverviewLayoutKeepsOrderHidesAndRepairsMissingOrUnknownRows() {
        let configuration = OverviewModules(rawValue: "runner,connections,-summary,runner,unknown")
        XCTAssertEqual(OverviewModules.rows(configuration.visible).first, [.runner, .connections])
        XCTAssertEqual(configuration.hidden, [.summary])
        XCTAssertEqual(configuration.order.count, OverviewModule.allCases.count)
        XCTAssertEqual(OverviewModules(rawValue: configuration.rawValue), configuration)
        let allHidden = OverviewModule.allCases.map { "-" + $0.rawValue }.joined(separator: ",")
        XCTAssertEqual(OverviewModules(rawValue: allHidden).visible, OverviewModule.allCases)
    }

    func testSearchRankingFilteringAndInvalidationKeepOnlyIdentifiersInHistory() {
        let index = WorkspaceSearchIndex()
        let first = WorkspaceEntry(id: .server(UUID()), title: "North", subtitle: "服务器")
        let second = WorkspaceEntry(id: .server(UUID()), title: "North", subtitle: "服务器")
        let project = WorkspaceEntry(id: .project(UUID()), title: "North production", subtitle: "项目")
        let entries = [project, first, second]
        let hits = index.matches("north", entries: entries)
        XCTAssertEqual(hits.map(\.id), [first.id, second.id, project.id])
        XCTAssertNotEqual(hits[0].subtitle, hits[1].subtitle)
        XCTAssertEqual(index.matches("north", entries: entries, kind: .project).map(\.id), [project.id])
        XCTAssertEqual(index.matches("north", entries: entries, recent: [second.id]).first?.id, second.id)
        XCTAssertTrue(index.matches("north", entries: [.init(id: first.id, title: "South", subtitle: first.subtitle)]).isEmpty)
        var recent = WorkspaceRecentResources()
        for _ in 0...15 { recent.record(.task(UUID())) }
        [first.id, second.id, first.id, .tool(.fileSync), .approval(UUID())].forEach { recent.record($0) }
        XCTAssertEqual(recent.targets.count, 12)
        XCTAssertEqual(Array(recent.targets.prefix(2)), [first.id, second.id])
        XCTAssertFalse(recent.rawValue.contains(first.title))
        XCTAssertEqual(WorkspaceRecentResources(rawValue: recent.rawValue), recent)
    }

    func testTrustOutranksWatchFailureAndOnlyShortReasonsAreDisplayed() {
        var task = FileSyncTask(serverID: UUID(), realtime: .init())
        func items(trust: Set<UUID> = []) -> [WorkspaceEntry] {
            WorkspaceActivity.failures(tasks: [], snapshots: [:], sync: [task], running: [], trust: trust,
                                       watchFailures: [task.id: "timeout: hidden-host"])
        }
        XCTAssertEqual(items().map(\.subtitle), ["监听异常 · 连接超时"])
        task.log = "同步失败：permission denied: /hidden-path"
        XCTAssertEqual(items().map(\.subtitle), ["同步失败 · 权限不足"])
        XCTAssertEqual(items(trust: [task.id]).map(\.subtitle), ["文件同步 · 待确认服务器身份"])
        task.enabled = false
        task.log = ""
        XCTAssertTrue(items().isEmpty)
    }

    func testHistoryCapAndDuplicateVisitsKeepBothDirectionsConsistent() {
        var history = WorkspaceHistory()
        let pages: [SidebarDestination] = [.overview, .workspace, .terminal, .runner]
        for index in 1...80 {
            let page = pages[index % pages.count]
            history.visit(from: pages[(index - 1) % pages.count], to: page)
            history.visit(from: page, to: page)
        }
        XCTAssertNil(history.destination(.forward))
        for index in (17..<80).reversed() {
            XCTAssertEqual(history.move(.back), pages[index % pages.count])
        }
        XCTAssertNil(history.move(.back))
        for index in 18...80 {
            XCTAssertEqual(history.move(.forward), pages[index % pages.count])
        }
        XCTAssertNil(history.move(.forward))
    }

    func testOnlyRunnerIsADefaultSidebarShortcut() {
        let defaults = WorkspaceSidebarItems(pins: PinnedTools())
        XCTAssertEqual(defaults.shortcuts, [.runner])
        XCTAssertTrue(defaults.favorites.isEmpty)

        let pinned = WorkspaceSidebarItems(pins: PinnedTools(rawValue: "runner,servers,fileSync,terminal"))
        XCTAssertTrue(pinned.shortcuts.isEmpty)
        XCTAssertEqual(pinned.favorites, [.runner, .servers, .fileSync, .terminal])
    }

    func testShortSidebarReservesOpenPageRowsAndNeverAllocatesAPartialFavorite() {
        let items = WorkspaceSidebarItems(pins: PinnedTools(rawValue: "terminal,servers,fileSync,remoteFiles"))
        // 2 headers, 1 default shortcut, 4 open pages, and space for 3 favorites.
        let threeRows = CGFloat(34 * 2 + 33 * 8)
        XCTAssertEqual(items.visibleFavorites(height: threeRows, row: 33, heading: 34, opened: 8), 3)
        XCTAssertEqual(items.visibleFavorites(height: threeRows + 32, row: 33, heading: 34, opened: 8), 3)
        XCTAssertEqual(items.visibleFavorites(height: threeRows + 33, row: 33, heading: 34, opened: 8), 4)
        XCTAssertEqual(items.visibleFavorites(height: threeRows, row: 33, heading: 34, opened: 1), 4)
        XCTAssertEqual(items.visibleFavorites(height: 0, row: 33, heading: 34, opened: 8), 0)
    }

    func testOpenPagesIncludeEveryFeatureOnceWithoutReorderingShortcutsOrFavorites() {
        let all = OverviewToolLibrary.matches("")
        var navigation = WorkspaceNavigation()
        navigation.visit(from: .overview, to: .overview)
        XCTAssertTrue(navigation.openPages.isEmpty)
        var previous = SidebarDestination.overview
        for item in all + all.reversed() + [.overview] {
            navigation.visit(from: previous, to: item)
            previous = item
        }
        XCTAssertEqual(navigation.openPages, all)
        let pinned = [PinnedTools(), PinnedTools(rawValue: "terminal,appLanguage,runner,hotspot"),
                      PinnedTools(rawValue: all.map(\.rawValue).joined(separator: ","))]
        for pins in pinned {
            let rows = WorkspaceSidebarItems(pins: pins)
            let shortcuts = SidebarDestination.workspaceItems + rows.shortcuts + rows.favorites
            XCTAssertEqual(Set(shortcuts).count, shortcuts.count)
            XCTAssertEqual(rows.favorites, pins.destinations)
            XCTAssertTrue(shortcuts.filter { $0 != .overview }.allSatisfy(navigation.openPages.contains))
        }
    }

    func testRestoredPageIsClosableAndLastCloseReturnsToOverview() {
        var navigation = WorkspaceNavigation()
        navigation.visit(from: .radixCalculator, to: .radixCalculator)
        XCTAssertEqual(navigation.openPages, [.radixCalculator])
        XCTAssertEqual(navigation.close(.radixCalculator, selection: .radixCalculator), .overview)
        navigation.visit(from: .radixCalculator, to: .overview)
        XCTAssertTrue(navigation.openPages.isEmpty)
        XCTAssertNil(navigation.history.destination(.back))
        XCTAssertNil(navigation.history.destination(.forward))
    }

    func testClosingCurrentPrefersNextThenPreviousAndReopeningAppends() {
        var navigation = WorkspaceNavigation()
        navigation.visit(from: .overview, to: .terminal)
        navigation.visit(from: .terminal, to: .radixCalculator)
        navigation.visit(from: .radixCalculator, to: .servers)
        navigation.visit(from: .servers, to: .radixCalculator)
        XCTAssertEqual(navigation.openPages, [.terminal, .radixCalculator, .servers])
        XCTAssertEqual(navigation.close(.radixCalculator, selection: .radixCalculator), .servers)
        navigation.visit(from: .radixCalculator, to: .servers)
        XCTAssertEqual(navigation.history.destination(.back), .terminal)
        navigation.visit(from: .servers, to: .radixCalculator)
        XCTAssertEqual(navigation.openPages, [.terminal, .servers, .radixCalculator])
        XCTAssertEqual(navigation.close(.radixCalculator, selection: .radixCalculator), .servers)
        XCTAssertEqual(navigation.close(.terminal, selection: .servers), .servers)
        XCTAssertEqual(navigation.close(.terminal, selection: .servers), .servers)
        XCTAssertEqual(navigation.openPages, [.servers])
        XCTAssertEqual(navigation.close(.servers, selection: .servers), .overview)
        XCTAssertTrue(navigation.openPages.isEmpty)
    }

    func testBackgroundClosePrunesRepeatedVisitsAndPreservesForwardHistory() {
        var navigation = WorkspaceNavigation()
        navigation.visit(from: .overview, to: .terminal)
        navigation.visit(from: .terminal, to: .runner)
        navigation.visit(from: .runner, to: .terminal)
        navigation.visit(from: .terminal, to: .servers)
        XCTAssertEqual(navigation.history.move(.back), .terminal)
        navigation.visit(from: .servers, to: .terminal)
        XCTAssertEqual(navigation.close(.runner, selection: .terminal), .terminal)
        XCTAssertEqual(navigation.history.destination(.back), .overview)
        XCTAssertEqual(navigation.history.destination(.forward), .servers)
        XCTAssertEqual(navigation.openPages, [.terminal, .servers])
        XCTAssertEqual(navigation.close(.servers, selection: .terminal), .terminal)
        XCTAssertNil(navigation.history.destination(.forward))
        XCTAssertEqual(navigation.history.move(.back), .overview)
        XCTAssertEqual(navigation.close(.terminal, selection: .overview), .overview)
        XCTAssertNil(navigation.history.destination(.forward))
    }

    func testOnlyLeavingDirtyPageRequiresConfirmation() {
        XCTAssertTrue(WorkspaceChange.close(.appLanguage).leaves(.appLanguage))
        XCTAssertFalse(WorkspaceChange.close(.terminal).leaves(.appLanguage))
        XCTAssertFalse(WorkspaceChange.open(WorkspaceRoute(destination: .appLanguage)).leaves(.appLanguage))
        XCTAssertTrue(WorkspaceChange.open(WorkspaceRoute(destination: .runner)).leaves(.appLanguage))
    }

    func testLaunchpadStaysInFixedNavigationRegardlessOfStoredPinsAndSelection() {
        let pins = PinnedTools(rawValue: "workspace,runner,terminal,overview")
        XCTAssertEqual(pins.destinations, [.runner, .terminal])
        let rows = WorkspaceSidebarItems(pins: pins)
        XCTAssertFalse(rows.shortcuts.contains(.workspace))
        XCTAssertFalse(rows.favorites.contains(.workspace))
        XCTAssertEqual(SidebarDestination.workspaceItems, [.overview, .workspace, .aiChat])
    }

    func testAIChatIsPermanentSearchableAndParticipatesInNavigation() {
        let pins = PinnedTools(rawValue: "aiChat,terminal")
        XCTAssertEqual(pins.destinations, [.terminal])
        XCTAssertTrue(SidebarDestination.workspaceItems.contains(.aiChat))
        XCTAssertEqual(SidebarDestination.aiChat.systemImage, "sparkles")
        for term in ["AI", "问答", "聊天", "Chat", "Ollama"] {
            XCTAssertEqual(OverviewToolLibrary.matches(term).first, .aiChat, term)
        }
        var history = WorkspaceHistory()
        history.visit(from: .workspace, to: .aiChat)
        history.visit(from: .aiChat, to: .codexChats)
        XCTAssertEqual(history.move(.back), .aiChat)
        XCTAssertEqual(history.move(.forward), .codexChats)
    }

    func testConfirmingLaunchpadAfterInlineEditingPreservesHistoryInBothDirections() {
        var history = WorkspaceHistory()
        history.visit(from: .appLanguage, to: .workspace)
        history.visit(from: .workspace, to: .environmentVariables)
        let request = LaunchpadNavigation.history(.back)
        XCTAssertEqual(history.destination(.back), .workspace)
        XCTAssertNil(history.destination(.forward))
        XCTAssertEqual(request.confirm(in: &history), .workspace)
        history.visit(from: .environmentVariables, to: .workspace)
        XCTAssertEqual(history.destination(.forward), .environmentVariables)
        XCTAssertEqual(history.move(.back), .appLanguage)
        XCTAssertEqual(LaunchpadNavigation.history(.forward).confirm(in: &history), .workspace)
        history.visit(from: .appLanguage, to: .workspace)
        XCTAssertEqual(history.destination(.forward), .environmentVariables)
        XCTAssertNil(request.confirm(in: &history), "A stale request must not move to another tool")
        XCTAssertEqual(history.move(.forward), .environmentVariables)
        XCTAssertEqual(LaunchpadNavigation.direct.confirm(in: &history), .workspace)
        history.visit(from: .environmentVariables, to: .workspace)
        XCTAssertEqual(history.destination(.back), .environmentVariables)
    }

    func testSidebarContainsEveryDestinationOnce() {
        let items = SidebarDestination.workspaceItems + ToolSection.allCases.flatMap(\.destinations)
        XCTAssertEqual(items.count, 25)
        XCTAssertEqual(Set(items), Set(SidebarDestination.allCases))
    }

    func testRadixCalculatorIsSearchableAndPinnable() {
        XCTAssertEqual(SidebarDestination.radixCalculator.section, .development)
        for term in ["程序员计算器", "进制计算器", "二进制转换", "位运算", "小数转换", "浮点数", "类型推测", "IEEE 754", "IEEE754", "HEX", "binary"] {
            XCTAssertEqual(OverviewToolLibrary.matches(term).first, .radixCalculator, term)
        }
        XCTAssertEqual(PinnedTools(rawValue: "radixCalculator").destinations, [.radixCalculator])
        var recent = RecentTools()
        recent.record(.radixCalculator)
        XCTAssertEqual(RecentTools(rawValue: recent.rawValue).destinations, [.radixCalculator])
    }

    func testDesktopPetIsSearchableAndPinnable() {
        XCTAssertEqual(SidebarDestination.desktopPet.section, .productivity)
        for term in ["桌宠", "耳机", "喇叭", "音响", "Codex pet", "AirPods", "二次元", "美少女", "机器人", "机械喵子", "Nyako", "小澄", "白狐", "新邮件提醒", "Apple Mail"] {
            XCTAssertEqual(OverviewToolLibrary.matches(term).first, .desktopPet, term)
        }
        XCTAssertEqual(PinnedTools(rawValue: "desktopPet").destinations, [.desktopPet])
    }

    func testBitwardenIsSearchableAndPinnable() {
        XCTAssertEqual(SidebarDestination.bitwarden.section, .productivity)
        for term in ["Bitwarden", "密码查询", "密码库", "复制密码", "效率 密码", "bw", "Password", "vault"] {
            XCTAssertEqual(OverviewToolLibrary.matches(term).first, .bitwarden, term)
        }
        let pins = PinnedTools(rawValue: "bitwarden")
        XCTAssertEqual(WorkspaceSidebarItems(pins: pins).favorites, [.bitwarden])
        XCTAssertEqual(OverviewShortcuts(recent: RecentTools(), pins: pins, showFavorites: true).items, [.bitwarden])
    }

    func testSearchFindsFunctionsByExistingNameProtocolAndCategory() {
        XCTAssertTrue(SidebarDestination.developer.matches("开发工具"))
        XCTAssertTrue(SidebarDestination.remoteFiles.matches(" sftp   文件 "))
        XCTAssertTrue(SidebarDestination.servers.matches("XEN"))
        XCTAssertTrue(SidebarDestination.environmentVariables.matches("开发 PATH"))
        XCTAssertFalse(SidebarDestination.autoArchive.matches("PATH"))
        XCTAssertTrue(SidebarDestination.allCases.allSatisfy { $0.matches($0.title) })
    }

    func testRecentToolsRestoreExistingHistoryAndKeepSixDistinctTools() {
        var recent = RecentTools(rawValue: "settings,runner,removed,terminal,runner,catalog,servers,autoArchive,remoteFiles,portManager")
        XCTAssertEqual(recent.destinations, [.runner, .terminal, .servers, .autoArchive, .remoteFiles, .portManager])
        recent.record(.terminal)
        recent.record(.codexChats)
        recent.record(.overview)
        XCTAssertEqual(RecentTools(rawValue: recent.rawValue).destinations,
                       [.codexChats, .terminal, .runner, .servers, .autoArchive, .remoteFiles])
    }

    func testPinsRememberInsertionOrderAndCanBeRemoved() {
        var pins = PinnedTools()
        XCTAssertTrue(pins.destinations.isEmpty)
        pins.pin(.portManager)
        pins.pin(.terminal)
        pins.pin(.portManager)
        var restored = PinnedTools(rawValue: pins.rawValue)
        XCTAssertEqual(restored.destinations, [.portManager, .terminal])
        restored.unpin(.portManager)
        XCTAssertEqual(PinnedTools(rawValue: restored.rawValue).destinations, [.terminal])
    }

    func testRestoringPinsSkipsUnknownToolsDuplicatesAndNonToolPages() {
        let pins = PinnedTools(rawValue: "catalog,runner,removedTool,settings,runner,,remoteFiles")
        XCTAssertEqual(pins.destinations, [.runner, .remoteFiles])
    }
}
