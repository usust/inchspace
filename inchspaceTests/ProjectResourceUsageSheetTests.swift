import AppKit
import Observation
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ProjectResourceUsageSheetTests: XCTestCase {
    @Observable fileprivate final class Presentation {
        var request: ProjectResourceUsageSheet.Request
        var current = true
        var closes = 0

        init(_ snapshot: ProjectResourceUsage.Snapshot) {
            request = .init(snapshot: snapshot)
        }
    }

    private struct Host: View {
        let presentation: Presentation

        var body: some View {
            ProjectResourceUsageSheet(request: presentation.request, isCurrent: presentation.current) {
                presentation.closes += 1
            }
            .id(presentation.request.id)
        }
    }

    private func presentation(damaged: Bool = false) -> Presentation {
        let ref = ProjectReference(kind: .task, objectID: UUID())
        let project = WorkspaceProject(name: "项目甲", resources: damaged ? [ref, ref] : [ref])
        return Presentation(.init(projects: [project], labels: [.init(id: ref, title: "项目构建")], unknown: []))
    }

    func testChangedSnapshotStaysHiddenUntilANewRequest() async throws {
        let state = presentation()
        let panel = try ReviewPanelTestHost(Host(presentation: state), width: 540, height: 460)
        defer { panel.close() }
        try await panel.waitFor("需核对")
        XCTAssertNotNil(panel.control(NSSearchField.self))
        state.current = false
        try await panel.waitFor("项目或资源已变化")
        XCTAssertNil(panel.control(NSSearchField.self))
        state.current = true
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(panel.text.contains("项目或资源已变化"))
        XCTAssertFalse(panel.text.contains("项目构建"))
        XCTAssertNil(panel.control(NSSearchField.self))
        try panel.press("关闭")
        XCTAssertEqual(state.closes, 1)
        state.request = .init(snapshot: state.request.snapshot)
        try await panel.waitFor("需核对")
        XCTAssertNotNil(panel.control(NSSearchField.self))
        XCTAssertFalse(panel.text.contains("项目或资源已变化"))
    }

    func testInvalidInputDoesNotShowAPartialReport() async throws {
        let state = presentation(damaged: true)
        let panel = try ReviewPanelTestHost(Host(presentation: state), width: 540, height: 460)
        defer { panel.close() }
        let text = try await panel.waitFor("无法汇总资源引用")
        XCTAssertFalse(text.contains("项目构建"))
        XCTAssertNil(panel.control(NSSearchField.self))
        try panel.press("关闭")
        XCTAssertEqual(state.closes, 1)
    }
}
