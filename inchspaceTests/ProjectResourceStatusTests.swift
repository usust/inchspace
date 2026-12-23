import XCTest
@testable import inchspace

@MainActor
final class ProjectResourceStatusTests: XCTestCase {
    func testCommandsUseRunnerBadgesAndOnlyFailuresNeedAttention() {
        let task = RunnerTask(name: "预览", command: "preview", workingDirectoryPath: "/fixture",
                              launchMode: .temporary, environment: [])
        let states: [RunnerTaskState] = [.stopped, .starting, .running, .paused, .failed]
        for state in states {
            let row = ProjectResource.command(task, group: "站点", state: state)
            XCTAssertEqual(row.status?.text, state.title)
            XCTAssertEqual(row.status?.severity, state.severity)
            XCTAssertEqual(row.status?.symbol, state.symbol)
            XCTAssertEqual(row.problem, state == .failed)
            XCTAssertEqual(row.menuTitle, "预览 · 命令任务 · 站点")
        }
    }

    func testSyncTrustTakesPriorityOverActivityFailureAndWatcher() {
        let task = FileSyncTask(serverID: UUID(), log: "同步失败：旧错误")
        let row = ProjectResource.sync(task, server: nil, active: true, awaitingTrust: true, hasIssue: true)
        XCTAssertEqual(row.status?.text, "待确认服务器身份")
        XCTAssertEqual(row.status?.severity, .pending)
        XCTAssertTrue(row.problem)
        let trustOnly = ProjectResource.sync(.init(serverID: UUID()), server: nil, active: false,
                                             awaitingTrust: true, hasIssue: false)
        XCTAssertTrue(trustOnly.problem)
    }

    func testRunningSyncHidesOldFailureAndShowsOutstandingWatcherWarning() {
        let task = FileSyncTask(serverID: UUID(), log: "同步失败：旧错误")
        for hasIssue in [true, false] {
            let row = ProjectResource.sync(task, server: nil, active: true, awaitingTrust: false, hasIssue: hasIssue)
            XCTAssertEqual(row.status?.text, hasIssue ? "同步中 · 检查监听" : "同步中")
            XCTAssertEqual(row.status?.severity, hasIssue ? .warning : .inProgress)
            XCTAssertEqual(row.problem, hasIssue)
        }
    }

    func testIdleSyncShowsFailureBeforeWatcherAndClearsResolvedIssue() {
        var task = FileSyncTask(serverID: UUID(), log: "同步失败：旧错误")
        func row(hasIssue: Bool) -> ProjectResource {
            ProjectResource.sync(task, server: nil, active: false, awaitingTrust: false, hasIssue: hasIssue)
        }
        for hasIssue in [true, false] {
            let failed = row(hasIssue: hasIssue)
            XCTAssertEqual(failed.status?.text, "同步失败")
            XCTAssertEqual(failed.status?.severity, .error)
            XCTAssertTrue(failed.problem)
        }
        task.log = "同步成功"
        let watcher = row(hasIssue: true)
        XCTAssertEqual(watcher.status?.text, "检查监听")
        XCTAssertEqual(watcher.status?.severity, .warning)
        XCTAssertTrue(watcher.problem)
        let resolved = row(hasIssue: false)
        XCTAssertNil(resolved.status)
        XCTAssertFalse(resolved.problem)
    }
}
