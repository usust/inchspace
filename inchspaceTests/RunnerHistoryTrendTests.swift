import XCTest
@testable import inchspace

nonisolated final class RunnerHistoryTrendTests: XCTestCase {
    private let task = RunnerTask(name: "构建", command: "fixture-only", workingDirectoryPath: "/fixture",
                                  launchMode: .temporary, environment: [])
    private let other = RunnerTask(name: "构建", command: "other", workingDirectoryPath: "/fixture",
                                   launchMode: .temporary, environment: [])

    @MainActor private func run(_ duration: Double, _ result: RunnerRun.Result = .completed,
                     end: Double = 100, for taskID: UUID? = nil) -> RunnerRun {
        RunnerRun(taskID: taskID ?? task.id, startedAt: Date(timeIntervalSinceReferenceDate: end - duration),
                  finishedAt: Date(timeIntervalSinceReferenceDate: end), exitCode: nil, result: result, output: "fixture-output")
    }

    @MainActor private func history(_ runs: [RunnerRun]) -> RunnerHistory {
        var history = RunnerHistory()
        history.retainOutput(true, for: task.id)
        for run in runs { history.record(run) }
        return history
    }

    @MainActor private func store(_ runs: [RunnerRun], unreadable: Bool = false) throws -> RunnerStore {
        let directory = URL.temporaryDirectory.appending(path: "RunnerTrend-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let persistence = RunnerPersistence(fileURL: directory.appending(path: "tasks.json"))
        try persistence.save(RunnerLibrary(tasks: [task, other]))
        let data = unreadable ? Data("[".utf8) : try JSONEncoder().encode(history(runs))
        try data.write(to: persistence.historyURL)
        return RunnerStore(persistence: persistence)
    }

    @MainActor func testChronologicalOrderStableTiesAndStatusCountsAreScopedToOneTask() {
        let first = run(10, end: 10), second = run(7, end: 20), third = run(1, end: 20)
        let failed = run(999, .failed), stopped = run(50, .stopped), launch = run(0, .launchFailed)
        let history = history([second, failed, first, stopped, third, launch, run(999, for: other.id)])
        let trend = RunnerHistoryTrend(history: history, taskID: task.id)
        XCTAssertEqual(trend.samples.map(\.id), [first, second, third, failed, stopped, launch].map(\.id))
        XCTAssertEqual(trend.count(.completed), 3)
        XCTAssertEqual(trend.count(.failed), 1)
        XCTAssertEqual(trend.count(.launchFailed), 1)
        XCTAssertEqual(trend.count(.stopped), 1)
        XCTAssertEqual(trend.median, 7)
        XCTAssertEqual(trend.latestChange, -6)
        XCTAssertTrue(history.records.contains { $0.output == "fixture-output" })
        XCTAssertFalse(String(reflecting: trend).contains("fixture-output"))
    }

    @MainActor func testInvalidDurationsAreVisibleButNeverCountAsZeroOrAffectStatistics() {
        let history = history([run(0), run(-4), run(8), run(.infinity), run(.nan), run(1, end: .infinity)])
        let trend = RunnerHistoryTrend(history: history, taskID: task.id)
        XCTAssertEqual(trend.samples.map(\.duration), [0, nil, 8, nil, nil, nil])
        XCTAssertNil(trend.samples.last?.finishedAt)
        XCTAssertEqual(trend.count(.completed), 6)
        XCTAssertEqual(trend.validCompletedCount, 2)
        XCTAssertEqual(trend.median, 4)
        XCTAssertEqual(trend.latestChange, 8)
    }

    @MainActor func testInsufficientCompletedSamplesAndEvenMedian() {
        for runs in [[], [run(2, .stopped), run(0, .launchFailed), run(1, .failed)], [run(-1)]] {
            let trend = RunnerHistoryTrend(history: history(runs), taskID: task.id)
            XCTAssertNil(trend.median)
            XCTAssertNil(trend.latestChange)
        }
        let single = RunnerHistoryTrend(history: history([run(0)]), taskID: task.id)
        XCTAssertEqual(single.median, 0)
        XCTAssertNil(single.latestChange)
        let even = RunnerHistoryTrend(history: history([run(100), run(2), run(4), run(4)]), taskID: task.id)
        XCTAssertEqual(even.median, 4)
        XCTAssertEqual(even.latestChange, 0)
    }

    @MainActor func testLocateReplacesDoubleSelectionAndOnlyExpandsAFilterThatHidesTheRun() throws {
        let one = run(5), two = run(4, .failed), three = run(2, .failed)
        let store = try store([one, two, three])
        let original = store.history
        for result: RunnerRun.Result? in [.failed, .completed, .stopped, nil] {
            var filter = result
            var selection = RunnerHistorySelection()
            let runs = RunnerHistoryResults(history: store.history, taskID: task.id, result: result).runs
            selection.toggle(two.id, in: runs)
            if result == .failed { XCTAssertEqual(selection.selected(in: runs).count, 2) }
            if result == .stopped { XCTAssertTrue(runs.isEmpty) }
            let location = RunnerTrendLocation(taskID: task.id, runID: one.id, result: .completed, originalFilter: result)
            let expands = result == .failed || result == .stopped
            XCTAssertEqual(location.actionTitle, expands ? "显示全部结果并定位" : "定位")
            XCTAssertTrue(location.select(in: store, selectedTask: task.id, filter: &filter, selection: &selection))
            XCTAssertEqual(filter, expands ? nil : result)
            let updated = [run(1)] + RunnerHistoryResults(history: store.history, taskID: task.id, result: filter).runs
            selection.reconcile(in: updated)
            XCTAssertEqual(selection.selected(in: updated).map(\.id), [one.id])
            XCTAssertFalse(selection.select(UUID(), in: updated))
            XCTAssertEqual(selection.selected(in: updated).map(\.id), [one.id])
        }
        XCTAssertEqual(original, store.history)
    }

    @MainActor func testStaleNavigationCannotDropFilterOrSelectAReplacement() throws {
        let target = run(5), visible = run(2, .failed)
        let initial = [target, visible] + (2..<RunnerHistory.taskLimit).map { run(Double($0)) }
        let store = try store(initial)
        let location = RunnerTrendLocation(taskID: task.id, runID: target.id, result: target.result, originalFilter: .failed)
        XCTAssertTrue(location.isCurrent(store: store, selectedTask: task.id, filter: .failed))
        XCTAssertFalse(location.isCurrent(store: store, selectedTask: task.id, filter: nil))
        XCTAssertFalse(location.isCurrent(store: store, selectedTask: other.id, filter: .failed))
        let evicted = try self.store(initial + [run(1)])
        let unreadable = try self.store([], unreadable: true)
        let moved = try self.store([RunnerRun(id: target.id, taskID: other.id, startedAt: target.startedAt,
                                              finishedAt: target.finishedAt, exitCode: 0, result: .completed)])
        let deleted = try self.store(initial)
        deleted.delete(task.id)
        XCTAssertTrue(store.clearHistory(task.id))
        for changed in [evicted, unreadable, moved, deleted, store] {
            var filter: RunnerRun.Result? = .failed
            var selection = RunnerHistorySelection()
            XCTAssertTrue(selection.select(visible.id, in: initial))
            XCTAssertFalse(location.select(in: changed, selectedTask: task.id, filter: &filter, selection: &selection))
            XCTAssertEqual(filter, .failed)
            XCTAssertEqual(selection.selected(in: initial).map(\.id), [visible.id])
        }
    }

    @MainActor func testAllTasksLocationUsesNewestFailureFromInsertionOrderAfterSuccessAndStop() throws {
        let failure = run(5, .failed, end: 10)
        let success = run(2, .completed, end: 20)
        let stopped = run(1, .stopped, end: 30)
        let store = try store([failure, success, stopped])
        let location = RunnerTrendLocation.allTasks(taskID: task.id, runID: failure.id,
                                                     result: .failed, originalFilter: nil)
        XCTAssertEqual(location.scope, .allTasksLatestFailure)
        XCTAssertTrue(location.isCurrent(store: store, selectedTask: nil, filter: nil))
        XCTAssertFalse(location.isCurrent(store: store, selectedTask: task.id, filter: nil))

        var filter: RunnerRun.Result?
        var selection = RunnerHistorySelection()
        XCTAssertTrue(location.select(in: store, selectedTask: nil, filter: &filter, selection: &selection))
        XCTAssertNil(filter)
        XCTAssertEqual(selection.selected(in: store.history.records).map(\.id), [failure.id])
    }

    @MainActor func testAllTasksFailurePriorityUsesRecordsOrderAndRejectsAnOlderFailureUUID() throws {
        // The newest failure has an earlier wall-clock timestamp. The history
        // insertion order remains authoritative when clocks move backwards.
        let old = run(5, .failed, end: 200)
        let completed = run(2, .completed, end: 300)
        let newest = run(1, .launchFailed, end: 100)
        let store = try store([old, completed, newest])
        let current = RunnerTrendLocation.allTasks(taskID: task.id, runID: newest.id,
                                                   result: .launchFailed, originalFilter: .failed)
        XCTAssertTrue(current.isCurrent(store: store, selectedTask: nil, filter: .failed))
        XCTAssertTrue(current.expandsFilter)
        XCTAssertEqual(current.destinationFilter, nil)
        XCTAssertEqual(current.actionTitle, "显示全部结果并定位")
        var filter: RunnerRun.Result? = .failed
        var selection = RunnerHistorySelection()
        XCTAssertTrue(current.select(in: store, selectedTask: nil, filter: &filter, selection: &selection))
        XCTAssertNil(filter)

        let oldUUID = RunnerTrendLocation.allTasks(taskID: task.id, runID: old.id,
                                                   result: .failed, originalFilter: nil)
        XCTAssertFalse(oldUUID.isCurrent(store: store, selectedTask: nil, filter: nil))
        let wrongResult = RunnerTrendLocation.allTasks(taskID: task.id, runID: newest.id,
                                                       result: .failed, originalFilter: nil)
        XCTAssertFalse(wrongResult.isCurrent(store: store, selectedTask: nil, filter: nil))
    }

    @MainActor func testAllTasksLocationRejectsFilterChangesUnreadableHistoryAndMissingTask() throws {
        let failure = run(1, .failed, end: 10)
        let store = try store([failure])
        let location = RunnerTrendLocation.allTasks(taskID: task.id, runID: failure.id,
                                                     result: .failed, originalFilter: .completed)
        XCTAssertFalse(location.isCurrent(store: store, selectedTask: nil, filter: nil))
        XCTAssertFalse(location.isCurrent(store: store, selectedTask: nil, filter: .failed))
        let unreadable = try self.store([], unreadable: true)
        XCTAssertFalse(location.isCurrent(store: unreadable, selectedTask: nil, filter: .completed))
        let deleted = try self.store([failure])
        deleted.delete(task.id)
        XCTAssertFalse(location.isCurrent(store: deleted, selectedTask: nil, filter: .completed))
    }
}
