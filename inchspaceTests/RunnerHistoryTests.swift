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
        let original = try Data(contentsOf: persistence.historyURL)
        XCTAssertFalse(damaged.clearHistory(task.id))
        XCTAssertEqual(try Data(contentsOf: persistence.historyURL), original)
        XCTAssertTrue(damaged.clearHistory())
        XCTAssertFalse(damaged.historyUnreadable)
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
