import XCTest
@testable import inchspace

@MainActor
final class WorkspaceNavigationTests: XCTestCase {
    func testEveryRouteKeepsExactlyOneSidebarEntryWithOrWithoutPins() {
        let all = SidebarDestination.allCases
        let pinned = [PinnedTools(), PinnedTools(rawValue: "terminal,appLanguage,runner,hotspot"),
                      PinnedTools(rawValue: all.map(\.rawValue).joined(separator: ","))]
        for pins in pinned {
            let home = WorkspaceSidebarItems(selection: .overview, pins: pins)
            XCTAssertNil(home.current)
            for item in all {
                let rows = WorkspaceSidebarItems(selection: item, pins: pins)
                let visible = SidebarDestination.workspaceItems + rows.shortcuts + rows.favorites + [rows.current].compactMap { $0 }
                XCTAssertTrue(visible.contains(item), item.title)
                XCTAssertEqual(Set(visible).count, visible.count, item.title)
                XCTAssertEqual(rows.shortcuts, home.shortcuts)
                XCTAssertEqual(rows.favorites, pins.destinations)
            }
        }
    }

    func testLaunchpadStaysInFixedNavigationRegardlessOfStoredPinsAndSelection() {
        let pins = PinnedTools(rawValue: "workspace,runner,terminal,overview")
        XCTAssertEqual(pins.destinations, [.runner, .terminal])
        let rows = WorkspaceSidebarItems(selection: .workspace, pins: pins)
        XCTAssertNil(rows.current)
        XCTAssertFalse(rows.shortcuts.contains(.workspace))
        XCTAssertFalse(rows.favorites.contains(.workspace))
        XCTAssertEqual(SidebarDestination.workspaceItems, [.overview, .workspace, .aiChat])
    }

    func testAIChatIsPermanentSearchableAndParticipatesInNavigation() {
        let pins = PinnedTools(rawValue: "aiChat,terminal")
        XCTAssertEqual(pins.destinations, [.terminal])
        XCTAssertNil(WorkspaceSidebarItems(selection: .aiChat, pins: pins).current)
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
        XCTAssertEqual(items.count, 20)
        XCTAssertEqual(Set(items), Set(SidebarDestination.allCases))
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
