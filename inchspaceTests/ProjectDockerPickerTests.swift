import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ProjectDockerPickerTests: XCTestCase {
    private actor Client: ProjectDockerClient {
        private var offline = true

        func list() async throws -> [ProjectDockerContainer] {
            if offline {
                offline = false
                throw NSError(domain: "Fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "请启动 Docker 再刷新。"])
            }
            return [
                .init(id: "a", name: "postgres", state: "running", health: nil, startedAt: ""),
                .init(id: "b", name: "redis", state: "exited", health: nil, startedAt: "")
            ]
        }

        func inspect(_ nameOrID: String) async throws -> ProjectDockerContainer? { XCTFail(); return nil }
        func start(_ id: String) async throws { XCTFail() }
        func stop(_ id: String) async throws { XCTFail() }
    }

    func testSelectionPreservesOrderAndCanRemoveMissingContainers() {
        var names = ["missing"]
        let picker = ProjectDockerPicker(selection: Binding(get: { names }, set: { names = $0 }), client: Client())
        XCTAssertTrue(picker.isSelected("missing").wrappedValue)
        picker.isSelected("redis").wrappedValue = true
        picker.isSelected("postgres").wrappedValue = true
        picker.isSelected("redis").wrappedValue = true
        XCTAssertEqual(names, ["missing", "redis", "postgres"])
        picker.isSelected("missing").wrappedValue = false
        XCTAssertEqual(names, ["redis", "postgres"])
    }

    func testRefreshAndSearchKeepUnknownSelectionsWithoutDuplicatingKnownOnes() async throws {
        var names = ["missing", "redis"]
        let picker = ProjectDockerPicker(selection: Binding(get: { names }, set: { names = $0 }), client: Client())
        let panel = try ReviewPanelTestHost(picker, width: 531, height: 245)
        defer { panel.close() }
        try await panel.waitFor("请启动 Docker 再刷新")
        try await waitForRows(2, in: panel)
        try panel.press("刷新")
        try await waitForRows(3, in: panel)
        XCTAssertFalse(panel.text.contains("请启动 Docker 再刷新"))
        let search = try XCTUnwrap(panel.control(NSSearchField.self))
        search.stringValue = "  POSTGRES  "
        XCTAssertTrue(search.sendAction(search.action, to: search.target))
        try await waitForRows(1, in: panel)
        XCTAssertEqual(names, ["missing", "redis"])
    }

    private func waitForRows(_ count: Int, in panel: ReviewPanelTestHost) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while panel.control(NSTableView.self)?.numberOfRows != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
            panel.view.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, count)
    }

    func testStateBadgesDistinguishHealthAndLifecycle() {
        func container(_ state: String, _ health: String? = nil) -> ProjectDockerContainer {
            .init(id: "a", name: "redis", state: state, health: health, startedAt: "")
        }
        XCTAssertEqual(container("running").stateTitle, "运行中")
        XCTAssertEqual(container("running", "healthy").severity, .success)
        XCTAssertEqual(container("running", "starting").severity, .pending)
        XCTAssertEqual(container("running", "unhealthy").severity, .error)
        XCTAssertEqual(container("paused", "healthy").stateTitle, "已暂停")
        XCTAssertEqual(container("exited").stateTitle, "已停止")
    }
}
