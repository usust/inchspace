import AppKit
import XCTest
@testable import inchspace

@MainActor
final class RunnerHistoryFailuresViewTests: XCTestCase {
    private let first = UUID()
    private let second = UUID()

    private var names: RunnerHistoryTaskNames {
        let group = RunnerTaskGroup(name: "构建")
        let tasks = [first, second].map {
            RunnerTask(id: $0, name: "检查", command: "PRIVATE-COMMAND", workingDirectoryPath: "/PRIVATE-FOLDER",
                       launchMode: .temporary, environment: [], groupID: group.id)
        }
        return RunnerHistoryTaskNames(tasks: tasks, groups: [group])
    }

    private func report(_ events: [(UUID, RunnerRun.Result)]) -> RunnerHistoryFailures {
        var history = RunnerHistory()
        for (index, event) in events.enumerated() {
            let end = Date(timeIntervalSinceReferenceDate: TimeInterval(index))
            history.retainOutput(true, for: event.0)
            history.record(RunnerRun(taskID: event.0, startedAt: end.addingTimeInterval(-1), finishedAt: end,
                                     exitCode: nil, result: event.1, output: "PRIVATE-OUTPUT"))
        }
        return RunnerHistoryFailures(history: history)
    }

    private func host(_ report: RunnerHistoryFailures?, filter: RunnerRun.Result? = nil,
                      locate: @escaping (RunnerTrendLocation) -> Bool = { _ in XCTFail("Unexpected navigation"); return false }) throws -> ReviewPanelTestHost {
        try ReviewPanelTestHost(RunnerHistoryFailuresView(report: report, names: names, resultFilter: filter,
                                                          locate: locate), width: 760)
    }

    func testUnreadableNoHistoryAndNoFailuresHaveDistinctExplanations() async throws {
        let fixtures: [(RunnerHistoryFailures?, String)] = [
            (nil, "运行历史不可用"), (report([]), "还没有运行历史"),
            (report([(first, .completed), (second, .stopped)]), "没有失败记录")
        ]
        for (report, title) in fixtures {
            let panel = try host(report)
            defer { panel.close() }
            let text = try await panel.waitFor(title)
            XCTAssertEqual(text.contains("重置全部历史"), report == nil)
            XCTAssertNil(panel.button("定位"))
            XCTAssertNotNil(panel.button("返回运行历史"))
            XCTAssertEqual(panel.view.bounds.width, 760, accuracy: 1)
            XCTAssertLessThanOrEqual(panel.view.fittingSize.height, 470)
        }
    }

    func testSameNamesFailuresAndStoppedStatusWithoutOutputOrCommands() async throws {
        let history = report([(first, .failed), (first, .completed), (first, .launchFailed), (first, .stopped),
                              (second, .failed), (second, .completed)])
        let panel = try host(history)
        defer { panel.close() }
        let text = try await panel.waitFor("失败后尚无成功完成记录")
        XCTAssertTrue(text.contains("失败后已有成功完成记录"), text)
        XCTAssertTrue(text.contains("已停止"), text)
        XCTAssertTrue(text.contains("运行失败 1 次 · 启动失败 1 次"), text)
        for id in [first, second] {
            let name = try XCTUnwrap(names[id])
            XCTAssertTrue(text.contains(name), text)
        }
        XCTAssertFalse(text.contains("PRIVATE-"), text)
    }

    func testFilterExpansionPressDeliversMatchingFailureAndFailedLocateKeepsSheet() async throws {
        let history = report([(first, .failed), (second, .launchFailed)])
        var received: [RunnerTrendLocation] = []
        let panel = try host(history, filter: .completed) { location in
            received.append(location)
            return false
        }
        defer { panel.close() }
        let title = "显示全部结果并定位"
        try await panel.waitFor(title)
        try panel.press(title)
        let text = try await panel.waitFor("最近失败记录已变化，未定位")
        XCTAssertTrue(text.contains("已保留原筛选和当前选择"), text)
        XCTAssertEqual(received.count, 1)
        let location = try XCTUnwrap(received.first)
        XCTAssertEqual(location.scope, .allTasksLatestFailure)
        XCTAssertEqual(location.taskID, second)
        XCTAssertEqual(location.runID, history.rows.first?.latestFailureID)
        XCTAssertEqual(location.result, .launchFailed)
        XCTAssertEqual(location.originalFilter, .completed)
        XCTAssertTrue(location.expandsFilter)
        XCTAssertNotNil(panel.button(title))
    }

    func testDeletedTaskCannotNavigate() async throws {
        let panel = try host(report([(UUID(), .failed)]))
        defer { panel.close() }
        try await panel.waitFor("已删除任务")
        XCTAssertEqual(panel.buttonEnabled("定位"), false)
    }
}
