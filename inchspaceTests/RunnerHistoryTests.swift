import XCTest
@testable import inchspace

@MainActor
final class RunnerHistoryTests: XCTestCase {
    private func fixture() throws -> (URL, RunnerPersistence, RunnerStore, RunnerTask) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RunnerHistory-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let persistence = RunnerPersistence(fileURL: root.appendingPathComponent("tasks.json"))
        let store = RunnerStore(persistence: persistence)
        let task = RunnerTask(name: "fixture-name", command: "printf 'fixture-message\\n'; exit 127", workingDirectoryPath: root.path,
                              launchMode: .temporary, environment: [.init(key: "ZDOTDIR", value: root.path), .init(key: "FIXTURE", value: "fixture-value")])
        store.add(task)
        return (root, persistence, store, task)
    }

    private func run(_ store: RunnerStore, _ task: RunnerTask) async throws -> RunnerRun {
        try store.startApproved(task.id)
        for _ in 0..<250 {
            if store.snapshots[task.id]?.lastExitCode != nil { return try XCTUnwrap(store.history.runs(task.id).first) }
            try await Task.sleep(for: .milliseconds(20))
        }
        store.stop(task.id)
        throw RunnerError.processFailed("任务未按期结束")
    }

    func testCompletedDurationFreezesAndSensitiveTextIsAbsentByDefault() async throws {
        let (root, persistence, store, task) = try fixture()
        let result = try await run(store, task)
        XCTAssertEqual(result.result, .failed)
        XCTAssertEqual(result.exitCode, 127)
        XCTAssertTrue(result.hint?.contains("找不到命令") == true)
        XCTAssertEqual(store.snapshots[task.id]?.uptime, result.duration)
        XCTAssertNil(result.output)
        let persisted = try String(contentsOf: persistence.historyURL, encoding: .utf8)
        for value in [root.path, "fixture-", task.command, "ZDOTDIR"] { XCTAssertFalse(persisted.contains(value)) }
        let attributes = try FileManager.default.attributesOfItem(atPath: persistence.historyURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(RunnerStore(persistence: persistence).history, store.history)
        XCTAssertEqual(store.snapshots[task.id]?.uptime, result.duration)
    }

    func testOptInOnlyCollectsFutureRunsAndOptOutPurgesRetainedOutput() async throws {
        let (_, persistence, store, task) = try fixture()
        _ = try await run(store, task)
        store.retainOutput(true, for: task.id)
        var next = task
        next.command = "printf 'second-message\\n'"
        store.update(next)
        let result = try await run(store, next)
        XCTAssertEqual(result.result, .completed)
        XCTAssertEqual(result.output, "second-message")
        let restored = RunnerStore(persistence: persistence)
        XCTAssertEqual(restored.history.records.compactMap(\.output), ["second-message"])
        restored.retainOutput(false, for: task.id)
        XCTAssertTrue(RunnerStore(persistence: persistence).history.records.compactMap(\.output).isEmpty)
        XCTAssertEqual(restored.history.records.count, 2)
        restored.clearHistory(task.id)
        XCTAssertTrue(RunnerStore(persistence: persistence).history.records.isEmpty)
    }

    func testPythonBindingUsesRegisteredBinAndRefusesRemovedOrMovedEnvironment() async throws {
        let (root, _, store, base) = try fixture()
        let pythonStore = PythonEnvironmentStore(fileURL: root.appendingPathComponent("python.json"))
        store.pythonStore = pythonStore
        let folder = root.appendingPathComponent("env ' with spaces")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        for path in ["bin/activate", "pyvenv.cfg"] { try Data().write(to: folder.appendingPathComponent(path)) }
        let env = PythonEnvironment(name: "test", path: folder.path, workingDirectory: root.path)
        try FileManager.default.createSymbolicLink(atPath: env.pythonPath, withDestinationPath: "/bin/echo")
        try pythonStore.save(env)
        var task = base
        task.pythonEnvironmentID = env.id
        task.pythonEnvironmentPath = env.path
        task.command = #"[[ -z "$PYTHONHOME" && "$VIRTUAL_ENV/bin/python" = "$(command -v python)" && $# = 0 ]] && python local-fixture"#
        store.update(task)
        let run = try await run(store, task)
        XCTAssertEqual(run.exitCode, 0)
        XCTAssertTrue(store.snapshots[task.id]?.logs.contains { $0.message == "local-fixture" } == true)
        task.pythonEnvironmentPath = root.path
        store.update(task)
        XCTAssertThrowsError(try store.startApproved(task.id))
        try pythonStore.remove(env)
        XCTAssertThrowsError(try store.startApproved(task.id)) { XCTAssertTrue($0.localizedDescription.contains("已移除")) }
        XCTAssertNil(store.snapshots[task.id]?.startedAt)
        XCTAssertNil(store.snapshots[task.id]?.lastExitCode)
        XCTAssertEqual(store.history.records.first?.result, .launchFailed)
    }

    func testBoundedOutputAndHistoryLimits() {
        var tail = RunnerOutputTail()
        tail.append(String(repeating: "中文", count: 10_000))
        XCTAssertLessThanOrEqual(tail.text?.utf8.count ?? 0, RunnerHistory.outputLimit)
        tail.append(String(repeating: "\nrow", count: 130))
        XCTAssertEqual(tail.text?.split(separator: "\n").count, RunnerHistory.lineLimit)
        var history = RunnerHistory()
        let id = UUID()
        for index in 0...250 {
            history.record(RunnerRun(taskID: index > 205 ? id : UUID(), startedAt: .now, finishedAt: .now,
                                     exitCode: 0, result: .completed, output: "private"))
        }
        XCTAssertEqual(history.runs(id).count, RunnerHistory.taskLimit)
        XCTAssertEqual(history.records.count, RunnerHistory.totalLimit)
        XCTAssertTrue(history.records.compactMap(\.output).isEmpty)
        history.clear(nil)
        XCTAssertTrue(history.records.isEmpty)
    }

    func testSelectionAllowsDeselectingTheDefaultAndComparingOtherRuns() {
        let id = UUID()
        let items = (0..<3).map { _ in RunnerRun(taskID: id, startedAt: .now, finishedAt: .now, exitCode: 0, result: .completed) }
        var selection = RunnerHistorySelection()
        XCTAssertEqual(selection.selected(in: items), [items[0]])
        selection.toggle(items[0].id, in: items)
        XCTAssertTrue(selection.selected(in: items).isEmpty)
        selection.toggle(items[2].id, in: items)
        XCTAssertEqual(selection.selected(in: items), [items[2]])
        selection.toggle(items[1].id, in: items)
        XCTAssertEqual(selection.selected(in: items), [items[1], items[2]])
        selection.toggle(items[0].id, in: items)
        XCTAssertEqual(selection.selected(in: items), [items[0]])
    }

    private func record(_ taskID: UUID, _ result: RunnerRun.Result) -> RunnerRun {
        RunnerRun(taskID: taskID, startedAt: .now, finishedAt: .now, exitCode: nil, result: result)
    }

    func testResultFilterUsesOutcomeWithinChosenTaskOrAllTasks() {
        let a = UUID(), b = UUID()
        let outcomes = RunnerRun.Result.allCases
        XCTAssertEqual(outcomes, [.completed, .stopped, .failed, .launchFailed])
        var history = RunnerHistory()
        for outcome in outcomes { history.record(record(a, outcome)) }
        let latest = record(b, .failed)
        history.record(latest)
        let all = RunnerHistoryResults(history: history, taskID: nil, result: nil)
        XCTAssertEqual(all.runs, history.records)
        XCTAssertEqual(all.countText, "共 5 条")
        XCTAssertFalse(all.filtered)
        let failures = RunnerHistoryResults(history: history, taskID: nil, result: .failed)
        XCTAssertEqual(failures.runs.map(\.taskID), [b, a])
        XCTAssertEqual(failures.countText, "匹配 2 条，共 5 条")
        for outcome in outcomes {
            let filtered = RunnerHistoryResults(history: history, taskID: a, result: outcome)
            XCTAssertEqual(filtered.total, 4)
            XCTAssertEqual(filtered.hidden, 3)
            XCTAssertEqual(filtered.runs.map(\.result), [outcome])
        }
        let empty = RunnerHistoryResults(history: history, taskID: b, result: .launchFailed)
        XCTAssertEqual(empty.countText, "匹配 0 条，共 1 条")
        XCTAssertEqual(RunnerHistoryResults(history: history, taskID: UUID(), result: nil).total, 0)
    }

    func testComparisonSelectionFollowsLatestUntilChosenAndDropsExpiredIDs() {
        let id = UUID()
        let a = record(id, .failed), b = record(id, .failed), c = record(id, .failed)
        var selection = RunnerHistorySelection()
        selection.toggle(c.id, in: [b, a]) // Stale click outside the result filter.
        XCTAssertEqual(selection.selected(in: [c, b, a]), [c])
        selection.toggle(a.id, in: [b, a])
        selection.reconcile(in: [c, b, a])
        XCTAssertEqual(selection.selected(in: [c, b, a]), [b, a])
        selection.reconcile(in: [c, b])
        XCTAssertEqual(selection.selected(in: [c, b, a]), [b])
        selection.reconcile(in: [])
        XCTAssertEqual(selection.selected(in: [c, b, a]), [c])
        selection.toggle(c.id, in: [c, b, a])
        selection.reconcile(in: [b, a])
        XCTAssertTrue(selection.selected(in: [record(id, .failed), b, a]).isEmpty)
    }

    func testOnlyDuplicateTaskNamesIncludeGroupAndSiblingNumber() throws {
        let (_, _, _, task) = try fixture()
        let group = RunnerTaskGroup(name: "文档")
        var sibling = task, sameGroup = task, unique = task
        sibling.id = UUID()
        sibling.groupID = group.id
        sameGroup.id = UUID()
        sameGroup.groupID = group.id
        unique.id = UUID()
        unique.name = "构建"
        unique.groupID = group.id
        let names = RunnerHistoryTaskNames(tasks: [task, sibling, sameGroup, unique], groups: [group])
        XCTAssertEqual(names[task.id], "fixture-name · 未分组")
        XCTAssertEqual(names[sibling.id], "fixture-name · 文档 · 同名 1/2")
        XCTAssertEqual(names[sameGroup.id], "fixture-name · 文档 · 同名 2/2")
        XCTAssertEqual(names[unique.id], "构建")
        XCTAssertNil(names[UUID()])
    }

    func testClearSnapshotCoversHiddenRunsAndCannotExpandAfterDeletion() throws {
        let (_, persistence, library, task) = try fixture()
        var other = task
        other.id = UUID()
        library.add(other)
        var history = RunnerHistory()
        let failed = record(task.id, .failed), completed = record(task.id, .completed)
        history.record(failed)
        history.record(completed)
        history.record(record(other.id, .failed))
        try JSONEncoder().encode(history).write(to: persistence.historyURL)
        let store = RunnerStore(persistence: persistence)
        let request = try XCTUnwrap(RunnerHistoryClearRequest(store: store, taskID: task.id, result: .failed))
        XCTAssertTrue(request.title.contains("fixture-name · 未分组 · 同名 1/2"))
        XCTAssertEqual(request.recordIDs, [completed.id, failed.id])
        XCTAssertEqual(request.hidden, 1)
        XCTAssertTrue(request.message.contains("未匹配的 1 条"))
        XCTAssertTrue(request.isCurrent(store: store, taskID: task.id, result: .failed))
        XCTAssertFalse(request.isCurrent(store: store, taskID: task.id, result: .completed))
        XCTAssertFalse(request.isCurrent(store: store, taskID: other.id, result: .failed))
        XCTAssertFalse(request.isCurrent(store: store, taskID: nil, result: .failed))
        let all = try XCTUnwrap(RunnerHistoryClearRequest(store: store, taskID: nil, result: .launchFailed))
        XCTAssertEqual(all.hidden, 3)
        XCTAssertEqual(all.recordIDs.count, 3)
        store.delete(task.id)
        XCTAssertNil(RunnerHistoryClearRequest(store: store, taskID: task.id, result: .failed))
        XCTAssertFalse(request.isCurrent(store: store, taskID: task.id, result: .failed))
        XCTAssertFalse(request.isCurrent(store: store, taskID: nil, result: .failed))
        XCTAssertFalse(all.isCurrent(store: store, taskID: nil, result: .launchFailed))
        XCTAssertEqual(store.history.records.map(\.taskID), [other.id])
    }

    func testClearSnapshotDetectsRenamesAndReplacementsEvenWhenCountsAreUnchanged() throws {
        let (_, persistence, empty, task) = try fixture()
        XCTAssertNil(RunnerHistoryClearRequest(store: empty, taskID: nil, result: nil))
        var history = RunnerHistory()
        for _ in 0..<RunnerHistory.taskLimit { history.record(record(task.id, .completed)) }
        try JSONEncoder().encode(history).write(to: persistence.historyURL)
        let store = RunnerStore(persistence: persistence)
        let request = try XCTUnwrap(RunnerHistoryClearRequest(store: store, taskID: task.id, result: .failed))
        XCTAssertEqual(request.hidden, RunnerHistory.taskLimit)
        history.record(record(task.id, .completed))
        try JSONEncoder().encode(history).write(to: persistence.historyURL)
        let updated = RunnerStore(persistence: persistence)
        XCTAssertFalse(request.isCurrent(store: updated, taskID: task.id, result: .failed))
        var renamed = task
        renamed.name = "新名称"
        store.update(renamed)
        XCTAssertFalse(request.isCurrent(store: store, taskID: task.id, result: .failed))
    }

    func testTaskClearIgnoresNewRunsInOtherTasksAndPreservesTheirRecords() throws {
        let (_, persistence, library, task) = try fixture()
        var other = task
        other.id = UUID()
        other.name = "另一个任务"
        library.add(other)
        var history = RunnerHistory()
        history.retainOutput(true, for: task.id)
        history.record(record(task.id, .completed))
        history.record(record(task.id, .failed))
        try JSONEncoder().encode(history).write(to: persistence.historyURL)
        let store = RunnerStore(persistence: persistence)
        let request = try XCTUnwrap(RunnerHistoryClearRequest(store: store, taskID: task.id, result: .failed))
        let unrelated = record(other.id, .completed)
        history.record(unrelated)
        try JSONEncoder().encode(history).write(to: persistence.historyURL)
        let updated = RunnerStore(persistence: persistence)
        XCTAssertTrue(request.isCurrent(store: updated, taskID: task.id, result: .failed))
        XCTAssertTrue(updated.clearHistory(request.taskID))
        XCTAssertEqual(updated.history.records.map(\.id), [unrelated.id])
        XCTAssertTrue(updated.history.retaining.contains(task.id))
    }

    func testLoadingHistoryValidatesLimitsAndOutputConsent() throws {
        let (_, persistence, _, task) = try fixture()
        let rows = (0...RunnerHistory.taskLimit).map { _ in
            RunnerRun(taskID: task.id, startedAt: .now, finishedAt: .now, exitCode: 0, result: .completed, output: "unapproved")
        }
        func write(_ count: Int) throws {
            let records = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Array(rows.prefix(count))))
            try JSONSerialization.data(withJSONObject: ["records": records, "retaining": []]).write(to: persistence.historyURL)
        }
        try write(1)
        let restored = RunnerStore(persistence: persistence)
        XCTAssertNil(try XCTUnwrap(restored.history.records.first).output)
        try write(rows.count)
        let damaged = RunnerStore(persistence: persistence)
        XCTAssertTrue(damaged.historyUnreadable)
        XCTAssertNil(RunnerHistoryClearRequest(store: damaged, taskID: task.id, result: nil))
        let reset = try XCTUnwrap(RunnerHistoryClearRequest(store: damaged, taskID: nil, result: nil))
        XCTAssertTrue(reset.historyUnreadable)
        XCTAssertFalse(reset.message.contains("0 条"))
        XCTAssertFalse(reset.isCurrent(store: restored, taskID: nil, result: nil))
        let original = try Data(contentsOf: persistence.historyURL)
        XCTAssertFalse(damaged.clearHistory(task.id))
        XCTAssertEqual(try Data(contentsOf: persistence.historyURL), original)
        XCTAssertTrue(damaged.clearHistory())
        XCTAssertFalse(damaged.historyUnreadable)
        XCTAssertFalse(reset.isCurrent(store: damaged, taskID: nil, result: nil))
    }

    func testTailCountsBlankLinesAndSkipsIncompleteLeadingScalars() {
        var tail = RunnerOutputTail()
        tail.append(String(repeating: "文", count: 10_000))
        XCTAssertFalse(tail.text?.contains("�") ?? true)
        tail.append(String(repeating: "\n", count: 104) + "start\r\n\r\nend\n")
        XCTAssertFalse(tail.text?.contains("文") ?? true)
        XCTAssertTrue(tail.text?.hasSuffix("start\n\nend") == true)
    }

    func testRevealIncludesOnlyTheRequestedNonFavorite() throws {
        let (_, _, store, task) = try fixture()
        var favorite = task
        favorite.id = UUID()
        favorite.isFavorite = true
        store.add(favorite)
        store.duplicate(task)
        XCTAssertEqual(store.taskSections(favoritesOnly: true, including: task.id).flatMap(\.tasks).map(\.id), [task.id, favorite.id])
        XCTAssertEqual(store.taskSections(favoritesOnly: true).flatMap(\.tasks).map(\.id), [favorite.id])
    }
}
