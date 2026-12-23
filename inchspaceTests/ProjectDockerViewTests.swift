import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ProjectDockerViewTests: XCTestCase {
    private struct Client: ProjectDockerClient {
        let db = ProjectDockerContainer(id: "db", name: "postgres-dev", state: "running", health: "healthy", startedAt: "1")
        let cache = ProjectDockerContainer(id: "cache", name: "redis-cache", state: "exited", health: nil, startedAt: "2")

        func list() async throws -> [ProjectDockerContainer] { [db, cache] }
        func inspect(_ nameOrID: String) async throws -> ProjectDockerContainer? { try await list().first { $0.name == nameOrID } }
        func start(_ id: String) async throws { XCTFail() }
        func stop(_ id: String) async throws { XCTFail() }
    }

    private let project = WorkspaceProject(name: "开发服务", dockerContainers: ["postgres-dev", "redis-cache"])

    func testEditorCanSwitchToDockerAndSaveOnlyContainers() async throws {
        var saved: WorkspaceProject?
        let panel = try ReviewPanelTestHost(ProjectEditor(draft: project, catalog: [], client: Client()) { saved = $0 },
                                            width: 575, height: 504)
        defer { panel.close() }
        let picker = try XCTUnwrap(panel.control(NSSegmentedControl.self))
        XCTAssertEqual(picker.label(forSegment: 1), "Docker 容器")
        picker.selectedSegment = 1
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        try await panel.waitFor("已选 2 个")
        try await panel.waitFor("刷新")
        try panel.press("保存")
        XCTAssertEqual(saved, project)
    }

    func testCompactSummaryShowsHealthMissingAndManualRestart() async throws {
        let original = ProjectDockerUse(id: "db", name: "postgres-dev", startedAt: "earlier", managed: true)
        let view = ProjectDockerSummary(names: project.dockerContainers + ["missing"], client: Client(), busy: false,
                                        uses: [.init(use: original, shared: false)])
        let panel = try ReviewPanelTestHost(view, width: 384, height: 230)
        defer { panel.close() }
        let text = try await panel.waitFor("运行实例已变更")
        for label in ["健康", "已停止", "未找到", "刷新容器状态"] { XCTAssertTrue(text.contains(label), text) }
    }

    func testReviewShowsContainersBeforeCommandsAndWhichWillBeKept() async throws {
        let task = RunnerTask(name: "API 服务", command: "npm run dev", workingDirectoryPath: "/dev/web",
                              launchMode: .temporary, environment: [])
        var draft = project
        draft.resources = [ProjectAction.run(task).reference]
        draft.startup = Set(draft.resources)
        let launch = try ProjectLaunchPlan(project: draft) { _ in .run(task) }
        var didLaunch = false, didStop = false
        let startPanel = try ReviewPanelTestHost(ProjectLaunchReview(plan: launch) { didLaunch = true }, width: 540, height: 420)
        defer { startPanel.close() }
        let startText = try await startPanel.waitFor("API 服务")
        let db = try XCTUnwrap(startText.range(of: "postgres-dev"))
        let command = try XCTUnwrap(startText.range(of: "API 服务"))
        XCTAssertLessThan(db.lowerBound, command.lowerBound)
        XCTAssertFalse(didLaunch)
        try startPanel.press("确认启动项目")
        XCTAssertTrue(didLaunch)

        let containers: [ProjectStopPlan.Container] = [
            .init(use: .init(id: "cache", name: "redis-cache", startedAt: "1", managed: true), shared: false),
            .init(use: .init(id: "db", name: "postgres-dev", startedAt: "2", managed: false), shared: false)
        ]
        let run = ProjectCommandRun(id: UUID(), taskID: task.id, name: task.name, launchMode: task.launchMode)
        let stop = ProjectStopPlan(project: draft, runs: [run], containers: containers)
        let panel = try ReviewPanelTestHost(ProjectStopReview(plan: stop) { didStop = true }, width: 540, height: 420)
        defer { panel.close() }
        let text = try await panel.waitFor("原本就在运行，保留")
        for label in ["API 服务", "核对运行实例后停止", "redis-cache", "postgres-dev"] { XCTAssertTrue(text.contains(label), text) }
        XCTAssertFalse(didStop)
        try panel.press("确认停止项目")
        XCTAssertTrue(didStop)
    }
}
