import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class PinnedToolsTests: XCTestCase {
    func testMenuActionsLocateTheToolAgainAfterAnotherReorder() {
        var pins = PinnedTools(rawValue: "terminal,servers,fileSync,runner")
        XCTAssertTrue(pins.move(.runner, .first))
        XCTAssertTrue(pins.move(.servers, .down))
        XCTAssertEqual(pins.destinations, [.runner, .terminal, .fileSync, .servers])
        XCTAssertTrue(pins.move(.fileSync, .up))
        XCTAssertEqual(pins.destinations, [.runner, .fileSync, .terminal, .servers])

        pins.unpin(.fileSync)
        XCTAssertFalse(pins.move(.fileSync, .first))
        XCTAssertFalse(pins.move(.runner, .first))
        XCTAssertFalse(pins.move(.runner, .up))
        XCTAssertFalse(pins.move(.servers, .down))
        XCTAssertEqual(pins.destinations, [.runner, .terminal, .servers])
    }

    func testSidebarMovesOnlyVisibleRowsAndRejectsStaleDrags() {
        var pins = PinnedTools(rawValue: "terminal,servers,fileSync,runner,remoteFiles")
        let visible = Array(pins.destinations.prefix(3))
        XCTAssertEqual(pins.move(from: [0], to: 3, in: visible), .terminal)
        XCTAssertEqual(pins.destinations, [.servers, .fileSync, .terminal, .runner, .remoteFiles])
        XCTAssertNil(pins.move(from: [1], to: 0, in: visible))

        let beforeRemoval = pins.destinations
        pins.unpin(.runner)
        XCTAssertNil(pins.move(from: [3], to: 0, in: beforeRemoval))
        XCTAssertEqual(pins.destinations, [.servers, .fileSync, .terminal, .remoteFiles])
        XCTAssertEqual(WorkspaceSidebarItems(pins: pins).shortcuts, [.runner])
    }

    func testInvalidAndNoOpDropsDoNotChangeTheOrder() {
        var pins = PinnedTools(rawValue: "terminal,servers,fileSync,runner")
        let visible = Array(pins.destinations.prefix(3))
        XCTAssertNil(pins.move(from: [], to: 0, in: visible))
        XCTAssertNil(pins.move(from: [1, 3], to: 0, in: visible))
        XCTAssertNil(pins.move(from: [0], to: -1, in: visible))
        XCTAssertNil(pins.move(from: [0], to: 4, in: visible))
        XCTAssertNil(pins.move(from: [1], to: 2, in: visible))
        XCTAssertEqual(pins.destinations, [.terminal, .servers, .fileSync, .runner])
        var empty = PinnedTools()
        XCTAssertNil(empty.move(from: [0], to: 0, in: []))
        XCTAssertFalse(empty.move(.terminal, .down))
    }

    func testMovingAnOverflowItemIntoTheOverviewPersistsTheWholeOrder() throws {
        let suite = "PinnedToolsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = AppStorage(wrappedValue: PinnedTools(), PinnedTools.storageKey, store: defaults)
        let tools = Array(ToolSection.allCases.flatMap(\.destinations).prefix(12))
        storage.wrappedValue = PinnedTools(rawValue: tools.map(\.rawValue).joined(separator: ","))
        XCTAssertEqual(storage.wrappedValue.move(from: [11], to: 1, in: tools), tools[11])

        let restored = PinnedTools(rawValue: try XCTUnwrap(defaults.string(forKey: PinnedTools.storageKey)))
        var expected = tools
        expected.insert(expected.removeLast(), at: 1)
        XCTAssertEqual(restored.destinations, expected)
        XCTAssertEqual(WorkspaceSidebarItems(pins: restored).favorites, expected)
        XCTAssertEqual(OverviewShortcuts(recent: RecentTools(), pins: restored, showFavorites: true).items,
                       Array(expected.prefix(6)))
    }
}
