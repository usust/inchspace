import XCTest
@testable import inchspace

@MainActor
final class WorkspaceNavigationTests: XCTestCase {
    func testCatalogContainsEveryToolOnceAndExcludesSidebarPages() {
        let tools = ToolSection.allCases.flatMap(\.destinations)
        let otherRoutes = SidebarDestination.workspaceItems + [.settings]
        XCTAssertEqual(SidebarDestination.workspaceItems, [.overview, .workspace, .catalog])
        XCTAssertTrue(Set(tools).isDisjoint(with: otherRoutes))
        XCTAssertEqual(Set(tools + otherRoutes), Set(SidebarDestination.allCases))
        XCTAssertEqual(tools.count, Set(tools).count)
        XCTAssertTrue(SidebarDestination.quickTools.allSatisfy { tools.contains($0) })
    }

    func testSearchFindsFunctionsByExistingNameProtocolAndCategory() {
        XCTAssertTrue(SidebarDestination.developer.matches("开发工具"))
        XCTAssertTrue(SidebarDestination.remoteFiles.matches(" sftp   文件 "))
        XCTAssertTrue(SidebarDestination.servers.matches("XEN"))
        XCTAssertTrue(SidebarDestination.environmentVariables.matches("开发 PATH"))
        XCTAssertFalse(SidebarDestination.autoArchive.matches("PATH"))
        XCTAssertTrue(SidebarDestination.allCases.allSatisfy { $0.matches($0.title) })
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
