import Foundation
import XCTest
@testable import inchspace

nonisolated final class RunnerHistoryFailuresTests: XCTestCase {
    private let taskCurrent = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    private let taskKinds = UUID(uuidString: "10000000-0000-0000-0000-000000000002")!
    private let taskStopped = UUID(uuidString: "10000000-0000-0000-0000-000000000003")!
    private let taskNoSuccess = UUID(uuidString: "10000000-0000-0000-0000-000000000004")!

    @MainActor private func run(_ taskID: UUID, _ result: RunnerRun.Result, _ sequence: Int,
                                id: UUID = UUID(), output: String? = nil) -> RunnerRun {
        let finished = Date(timeIntervalSinceReferenceDate: TimeInterval(sequence))
        return RunnerRun(id: id, taskID: taskID,
                         startedAt: finished.addingTimeInterval(-1), finishedAt: finished,
                         exitCode: result == .failed ? 127 : nil, result: result, output: output)
    }

    @MainActor private func history(_ events: [(UUID, RunnerRun.Result)], retaining: Set<UUID> = []) -> RunnerHistory {
        var value = RunnerHistory()
        for id in retaining { value.retainOutput(true, for: id) }
        for (sequence, event) in events.enumerated() {
            value.record(run(event.0, event.1, sequence, output: "PRIVATE-OUTPUT-\(sequence)"))
        }
        return value
    }

    @MainActor func testSummarizesFailureClassesAndUsesInsertionOrderForPriority() throws {
        // Events are inserted oldest to newest. RunnerHistory stores them newest first,
        // which remains authoritative when the wall clock values are equal or reversed.
        let events: [(UUID, RunnerRun.Result)] = [
            (taskNoSuccess, .failed), (taskNoSuccess, .stopped),
            (taskStopped, .failed), (taskStopped, .completed), (taskStopped, .stopped),
            (taskCurrent, .completed), (taskCurrent, .failed),
            (taskKinds, .failed), (taskKinds, .launchFailed), (taskKinds, .completed), (taskKinds, .stopped)
        ]
        let report = RunnerHistoryFailures(history: history(events))

        XCTAssertEqual(report.total, events.count)
        XCTAssertEqual(report.rows.map(\.id), [taskCurrent, taskKinds, taskStopped, taskNoSuccess])

        let current = try XCTUnwrap(report.rows.first { $0.id == taskCurrent })
        XCTAssertEqual(current.latestResult, .failed)
        XCTAssertEqual(current.latestFailureResult, .failed)
        XCTAssertEqual(current.failedCount, 1)
        XCTAssertEqual(current.launchFailedCount, 0)
        XCTAssertFalse(current.hasSuccessAfterFailure)

        let kinds = try XCTUnwrap(report.rows.first { $0.id == taskKinds })
        XCTAssertEqual(kinds.latestResult, .stopped)
        XCTAssertEqual(kinds.latestFailureResult, .launchFailed)
        XCTAssertEqual(kinds.failedCount, 1)
        XCTAssertEqual(kinds.launchFailedCount, 1)
        XCTAssertTrue(kinds.hasSuccessAfterFailure)

        let stopped = try XCTUnwrap(report.rows.first { $0.id == taskStopped })
        XCTAssertEqual(stopped.latestResult, .stopped)
        XCTAssertEqual(stopped.latestFailureResult, .failed)
        XCTAssertTrue(stopped.hasSuccessAfterFailure)

        let noSuccess = try XCTUnwrap(report.rows.first { $0.id == taskNoSuccess })
        XCTAssertEqual(noSuccess.latestResult, .stopped)
        XCTAssertEqual(noSuccess.latestFailureResult, .failed)
        XCTAssertFalse(noSuccess.hasSuccessAfterFailure)
    }

    @MainActor func testNewestFailureAfterSuccessWinsAndWallClockDoesNotReorderIt() throws {
        let firstID = UUID()
        let secondID = UUID()
        var value = RunnerHistory()
        value.record(run(taskCurrent, .failed, 500, id: firstID))
        value.record(run(taskCurrent, .completed, 100, id: UUID()))
        value.record(run(taskCurrent, .launchFailed, -500, id: secondID))
        value.record(run(taskCurrent, .stopped, -700, id: UUID()))
        let report = RunnerHistoryFailures(history: value)
        let entry = try XCTUnwrap(report.rows.first)
        XCTAssertEqual(report.total, 4)
        XCTAssertEqual(entry.latestResult, .stopped)
        XCTAssertEqual(entry.latestFailureID, secondID)
        XCTAssertEqual(entry.latestFailureResult, .launchFailed)
        XCTAssertEqual(entry.failedCount, 1)
        XCTAssertEqual(entry.launchFailedCount, 1)
        XCTAssertFalse(entry.hasSuccessAfterFailure)
        XCTAssertEqual(entry.failedAt, Date(timeIntervalSinceReferenceDate: -500))
    }

    @MainActor func testFailureListKeepsTaskIDsDistinctForSameNamesAndDoesNotRetainOutput() throws {
        let group = RunnerTaskGroup(name: "构建")
        let first = RunnerTask(id: taskCurrent, name: "检查", command: "first", workingDirectoryPath: "/one",
                               launchMode: .temporary, environment: [], groupID: group.id)
        let second = RunnerTask(id: taskKinds, name: "检查", command: "second", workingDirectoryPath: "/two",
                                launchMode: .temporary, environment: [], groupID: group.id)
        let value = history([(taskCurrent, .failed), (taskKinds, .launchFailed)], retaining: [taskCurrent, taskKinds])
        XCTAssertTrue(value.records.allSatisfy { $0.output?.contains("PRIVATE-OUTPUT") == true })
        let report = RunnerHistoryFailures(history: value)
        XCTAssertEqual(Set(report.rows.map(\.id)), [taskCurrent, taskKinds])
        let labels = RunnerHistoryTaskNames(tasks: [first, second], groups: [group])
        XCTAssertNotEqual(labels[taskCurrent], labels[taskKinds])
        XCTAssertTrue(labels[taskCurrent]?.contains("同名") == true)
        XCTAssertTrue(labels[taskKinds]?.contains("同名") == true)
        XCTAssertFalse(String(reflecting: report).contains("PRIVATE-OUTPUT"))
        XCTAssertFalse(String(describing: report).contains("PRIVATE-OUTPUT"))
    }

    @MainActor func testTaskRetentionEvictsAnOldFailureAndCountsOnlyRetainedRecords() throws {
        var value = RunnerHistory()
        let oldID = UUID()
        value.record(run(taskCurrent, .failed, 0, id: oldID))
        for index in 1...RunnerHistory.taskLimit {
            value.record(run(taskCurrent, .completed, index))
        }
        XCTAssertEqual(value.runs(taskCurrent).count, RunnerHistory.taskLimit)
        XCTAssertFalse(value.records.contains { $0.id == oldID })
        let report = RunnerHistoryFailures(history: value)
        XCTAssertEqual(report.total, RunnerHistory.taskLimit)
        XCTAssertTrue(report.rows.isEmpty)

        value.record(run(taskCurrent, .launchFailed, 999))
        let updated = RunnerHistoryFailures(history: value)
        XCTAssertEqual(value.runs(taskCurrent).count, RunnerHistory.taskLimit)
        let entry = try XCTUnwrap(updated.rows.first)
        XCTAssertEqual(entry.latestResult, .launchFailed)
        XCTAssertEqual(entry.latestFailureResult, .launchFailed)
        XCTAssertEqual(entry.launchFailedCount, 1)
        XCTAssertEqual(entry.failedCount, 0)
    }

    @MainActor func testGlobalRetentionEvictsOldFailureAndCountsOnlyRetainedRecords() throws {
        let oldTask = UUID()
        var value = RunnerHistory()
        let oldFailureID = UUID()
        value.record(run(oldTask, .failed, 0, id: oldFailureID))
        for index in 1...RunnerHistory.totalLimit {
            value.record(run(UUID(), .completed, index))
        }
        XCTAssertEqual(value.records.count, RunnerHistory.totalLimit)
        XCTAssertFalse(value.records.contains { $0.id == oldFailureID })
        let report = RunnerHistoryFailures(history: value)
        XCTAssertEqual(report.total, RunnerHistory.totalLimit)
        XCTAssertTrue(report.rows.isEmpty)
    }

    @MainActor func testLocationCarriesAllTasksCallbackParametersAndRequestsFilterExpansion() throws {
        let failureID = UUID(uuidString: "30000000-0000-0000-0000-000000000001")!
        var value = RunnerHistory()
        value.record(run(taskCurrent, .failed, 10, id: failureID))
        let entry = try XCTUnwrap(RunnerHistoryFailures(history: value).rows.first)

        let location = entry.location(filter: .completed)
        XCTAssertEqual(location.scope, .allTasksLatestFailure)
        XCTAssertEqual(location.taskID, taskCurrent)
        XCTAssertEqual(location.runID, failureID)
        XCTAssertEqual(location.result, .failed)
        XCTAssertEqual(location.originalFilter, .completed)
        XCTAssertTrue(location.expandsFilter)
        XCTAssertNil(location.destinationFilter)
        XCTAssertEqual(location.actionTitle, "显示全部结果并定位")

        let all = entry.location(filter: nil)
        XCTAssertFalse(all.expandsFilter)
        XCTAssertNil(all.destinationFilter)
        XCTAssertEqual(all.actionTitle, "定位")
    }

}
