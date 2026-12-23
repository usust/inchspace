import XCTest
@testable import inchspace

@MainActor
final class RunnerOutputComparisonTests: XCTestCase {
    private func task() -> RunnerTask {
        RunnerTask(name: "测试", command: "", workingDirectoryPath: "", launchMode: .temporary, environment: [])
    }

    private func run(_ task: RunnerTask, _ end: TimeInterval, text: String?) -> RunnerRun {
        let date = Date(timeIntervalSince1970: end)
        return RunnerRun(taskID: task.id, startedAt: date.addingTimeInterval(-1), finishedAt: date,
                         exitCode: 0, result: .completed, output: text)
    }

    private func history(_ runs: [RunnerRun]) -> RunnerHistory {
        var history = RunnerHistory()
        for run in runs {
            history.retainOutput(true, for: run.taskID)
            history.record(run)
        }
        return history
    }

    private func request(_ history: RunnerHistory) throws -> RunnerOutputRequest {
        let visible = history.records
        var selection = RunnerHistorySelection()
        XCTAssertNil(RunnerOutputRequest(selection: selection, visible: visible))
        selection.toggle(visible[1].id, in: visible)
        XCTAssertNil(RunnerOutputRequest(selection: selection, visible: Array(visible.prefix(1))))
        return try XCTUnwrap(RunnerOutputRequest(selection: selection, visible: visible))
    }

    func testCompareVisibleRetainedOutputsInFinishOrderIncludingTies() async throws {
        let first = task(), second = task()
        let names = RunnerHistoryTaskNames(tasks: [first, second], groups: [])
        let left = run(first, 1, text: "start\nold\nready")
        let right = run(second, 2, text: "start\nnew\nready\nadded")
        for runs in [[left, right], [right, left]] {
            let data = history(runs)
            let request = try request(data)
            XCTAssertEqual(request.id, [left.id, right.id])
            let pair = try XCTUnwrap(request.resolve(history: data, names: names))
            XCTAssertEqual(pair.left.name, names[first.id])
            XCTAssertEqual(pair.right.name, names[second.id])
            XCTAssertNotEqual(pair.left.name, pair.right.name)
            let diff = try await pair.compare()
            XCTAssertEqual(diff.hunks, [1, 3])
            XCTAssertEqual(diff.counts[.added], 1)
            XCTAssertEqual(diff.counts[.changed], 1)
        }
        let tie = run(second, 1, text: "start\nold\nready")
        let data = history([left, tie])
        let request = try request(data)
        XCTAssertEqual(request.id, [left.id, tie.id])
        let pair = try XCTUnwrap(request.resolve(history: data, names: names))
        let diff = try await pair.compare()
        XCTAssertTrue(diff.hunks.isEmpty)
    }

    func testMissingOutputRevocationAndEvictionInvalidateOnlyAffectedComparisons() throws {
        let first = task(), second = task()
        let names = RunnerHistoryTaskNames(tasks: [first, second], groups: [])
        let left = run(first, 1, text: "old"), right = run(second, 2, text: "new")
        for inputs in [[left, run(second, 2, text: nil)], [run(first, 1, text: ""), right]] {
            let data = history(inputs)
            XCTAssertNil(try request(data).resolve(history: data, names: names))
        }
        let data = history([left, right])
        let request = try request(data)
        let original = try XCTUnwrap(request.resolve(history: data, names: names))
        XCTAssertNil(request.resolve(history: data, names: RunnerHistoryTaskNames(tasks: [second], groups: [])))
        var revoked = data
        revoked.retainOutput(false, for: first.id)
        XCTAssertEqual(revoked.records.map(\.id), data.records.map(\.id))
        XCTAssertNil(request.resolve(history: revoked, names: names))
        revoked.retainOutput(true, for: first.id)
        XCTAssertNil(request.resolve(history: revoked, names: names))
        var changed = data
        changed.record(run(second, 3, text: "newer"))
        XCTAssertEqual(request.resolve(history: changed, names: names), original)
        for _ in 0..<RunnerHistory.taskLimit { changed.record(run(second, 4, text: "other")) }
        XCTAssertNil(request.resolve(history: changed, names: names))
        changed = data
        changed.clear(first.id)
        XCTAssertNil(request.resolve(history: changed, names: names))
    }

    func testExactFragmentIdentityAndLongLines() async throws {
        let task = task()
        let names = RunnerHistoryTaskNames(tasks: [task], groups: [])
        let left = run(task, 1, text: "é")
        var right = run(task, 2, text: "e\u{301}")
        let data = history([left, right])
        let request = try request(data)
        let old = try XCTUnwrap(request.resolve(history: data, names: names))
        let diff = try await old.compare()
        XCTAssertEqual(diff.hunks, [0])
        right.output = "é"
        XCTAssertNotEqual(request.resolve(history: history([left, right]), names: names), old)
        right.output = String(repeating: "abc", count: 4_000)
        let long = try XCTUnwrap(request.resolve(history: history([left, right]), names: names))
        let segmented = try await long.compare()
        XCTAssertTrue(segmented.segmented)
        let cancelled = Task { try await long.compare() }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
    }
}
