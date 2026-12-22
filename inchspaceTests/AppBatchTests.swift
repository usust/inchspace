import XCTest
@testable import inchspace

@MainActor
final class AppBatchTests: XCTestCase {
    func testLargeFailureListBoundsDetailsButRetriesEveryFailedItem() async {
        let batch = AppBatchOperation<Int>()
        var calls = [[Int]]()
        let ids = Array(0..<550)
        batch.run(groups: [ids], title: "保存") { group in
            calls.append(group)
            if calls.count > 1 { return [:] }
            return Dictionary(uniqueKeysWithValues: group.map { ($0, $0 == 0 ? .skipped("跳过") : .failed("失败")) })
        }
        await finish(batch)
        XCTAssertEqual(batch.details.count, 500)
        XCTAssertEqual(batch.omittedDetails, 50)
        XCTAssertEqual(batch.finished, ids.count)
        batch.retry()
        await finish(batch)
        XCTAssertEqual(calls.last, Array(ids.dropFirst()))
        XCTAssertEqual(batch.omittedDetails, 0)
        XCTAssertTrue(batch.details.isEmpty)
    }

    func testRetryKeepsAtomicGroupBoundariesAndDeduplicates() async {
        let batch = AppBatchOperation<Int>()
        var calls: [[Int]] = []
        var successes: [Set<Int>] = []
        batch.run(groups: [[1, 2, 3], [3, 4], [5]], title: "保存") { ids in
            calls.append(ids)
            return calls.count == 1 ? [2: .failed("暂时不可写"), 3: .skipped("受保护")] : [:]
        } completion: { successes.append($0) }
        await finish(batch)
        XCTAssertEqual(calls, [[1, 2, 3], [4], [5]])
        XCTAssertEqual(successes, [[1, 4, 5]])
        XCTAssertEqual(batch.result, "保存 · 成功 3，跳过 1，失败 1")
        batch.retry()
        await finish(batch)
        XCTAssertEqual(calls.last, [2]); XCTAssertEqual(successes.last, [2]); XCTAssertFalse(batch.canRetry)
    }

    func testCancelFinishesCurrentWriteAndRefusesDuplicateSubmission() async {
        let batch = AppBatchOperation<String>()
        var submitted: [[String]] = []
        batch.run(groups: [["a", "b"], ["c"]], title: "写入") { group in
            submitted.append(group)
            batch.cancel()
            return [:]
        }
        batch.run(ids: ["duplicate"], title: "重复") { _ in XCTFail("运行期间应拒绝重复提交") }
        await finish(batch)
        XCTAssertEqual(submitted, [["a", "b"]]); XCTAssertEqual(batch.finished, 2)
        XCTAssertEqual(batch.result, "写入 · 成功 2，未执行 1")
    }

    func testSceneSelectionMigratesSingleIDAndPreservesOpaquePaths() throws {
        let id = UUID()
        XCTAssertEqual(SceneSelectionCache<UUID>().decode(id.uuidString), [id])
        let cache = SceneSelectionCache<String>()
        let paths = Set(["a,b", "/工作区/换\n行", "edit"])
        let raw = String(decoding: try JSONEncoder().encode(paths), as: UTF8.self)
        XCTAssertEqual(cache.decode(raw), paths)
        XCTAssertEqual(cache.decode(raw).intersection(["edit", "deleted"]), ["edit"])
        XCTAssertTrue(cache.decode("").isEmpty)
    }

    func testConfirmationIdentifiesFirstThreeAndConsequence() {
        XCTAssertEqual(AppBatchConfirmation.message(names: ["甲", "乙", "丙", "丁"], consequence: "无法撤销。"), "甲、乙、丙 等 4 项\n无法撤销。")
    }

    func testLaunchpadRangeUsesCurrentPageOrderAndCommandToggles() {
        let ids = (0..<5).map { _ in UUID() }
        let range = LaunchpadSelection.select(ids[1], visible: ids, current: [ids[4]], anchor: ids[3], extend: true, toggle: false)
        XCTAssertEqual(range, Set(ids[1...3]))
        XCTAssertEqual(LaunchpadSelection.select(ids[2], visible: ids, current: range, anchor: nil, extend: false, toggle: true), [ids[1], ids[3]])
    }

    func testRunnerDuplicateKeepsCommandAndDoesNotShareExecution() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: folder.appending(path: "tasks.json")))
        let task = RunnerTask(name: "构建", command: "pwd", workingDirectoryPath: folder.path, launchMode: .temporary, environment: [])
        store.add(task); store.duplicate(task)
        let copy = try XCTUnwrap(store.tasks.last)
        XCTAssertEqual(copy.name, "构建 副本"); XCTAssertNotEqual(copy.id, task.id)
        XCTAssertEqual(copy.command, task.command); XCTAssertEqual(copy.workingDirectoryPath, task.workingDirectoryPath)
        XCTAssertEqual(store.runningCount, 0)
    }

    private func finish<ID>(_ batch: AppBatchOperation<ID>) async {
        for _ in 0..<200 where batch.running { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(batch.running)
    }
}
