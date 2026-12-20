import XCTest
@testable import inchspace

@MainActor
final class WorkspaceNavigationTests: XCTestCase {
    func testOnlyRunnerIsADefaultSidebarShortcut() {
        let defaults = WorkspaceSidebarItems(pins: PinnedTools())
        XCTAssertEqual(defaults.shortcuts, [.runner])
        XCTAssertTrue(defaults.favorites.isEmpty)

        let pinned = WorkspaceSidebarItems(pins: PinnedTools(rawValue: "runner,servers,fileSync,terminal"))
        XCTAssertTrue(pinned.shortcuts.isEmpty)
        XCTAssertEqual(pinned.favorites, [.runner, .servers, .fileSync, .terminal])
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
        XCTAssertEqual(items.count, 23)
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
