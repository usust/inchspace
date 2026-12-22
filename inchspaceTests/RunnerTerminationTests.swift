import XCTest
@testable import inchspace

@MainActor
final class RunnerTerminationTests: XCTestCase {
    private func temporaryLibrary() throws -> RunnerPersistence {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RunnerTermination-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return RunnerPersistence(fileURL: root.appendingPathComponent("tasks.json"))
    }

    func testTerminationStopsPausedTemporaryRunAndLeavesBackgroundAndLoginRunsAlone() async throws {
        let persistence = try temporaryLibrary()
        let root = persistence.fileURL.deletingLastPathComponent().path
        func fixture(_ mode: RunnerLaunchMode) -> RunnerTask {
            RunnerTask(name: mode.title, command: "exec /bin/sleep 10", workingDirectoryPath: root, launchMode: mode,
                       environment: [.init(key: "HOME", value: root), .init(key: "ZDOTDIR", value: root)])
        }
        let temporary = fixture(.temporary)
        let persistent = [fixture(.background), fixture(.login)]
        let tasks = [temporary] + persistent
        // Seed the library directly. Adding a login task through the editor registers a system login item.
        try persistence.save(RunnerLibrary(tasks: tasks))
        let store = RunnerStore(persistence: persistence, terminationGrace: .milliseconds(250))
        for task in tasks { store.start(task.id) }
        defer { for task in tasks { store.stop(task.id) } }
        XCTAssertEqual(store.runningCount, 3)
        let originals = store.snapshots
        store.togglePause(temporary.id)
        XCTAssertEqual(store.snapshots[temporary.id]?.state, .paused)
        XCTAssertEqual(store.runningCount, 2)

        await store.prepareForTermination(timeout: .seconds(3))

        XCTAssertEqual(store.snapshots[temporary.id]?.state, .stopped)
        XCTAssertNil(store.snapshots[temporary.id]?.pid)
        XCTAssertEqual(store.history.runs(temporary.id).map(\.result), [.stopped])
        XCTAssertThrowsError(try store.startApproved(temporary.id))
        for task in persistent {
            XCTAssertEqual(store.snapshots[task.id]?.state, .running)
            XCTAssertEqual(store.snapshots[task.id]?.pid, originals[task.id]?.pid)
            XCTAssertFalse(store.isStopping(task.id))
            XCTAssertTrue(store.history.runs(task.id).isEmpty)
        }
        // Stop only the test fixtures and let the pipe readers and history writes finish before cleanup.
        for task in persistent { store.stop(task.id) }
        let deadline = ContinuousClock.now + .seconds(3)
        while store.snapshots.values.contains(where: { $0.pid != nil }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(store.snapshots.values.allSatisfy { $0.pid == nil })
    }

    func testFailedEditAndDeletePreserveSavedTaskAndHistory() throws {
        let persistence = try temporaryLibrary()
        let original = RunnerTask(name: "Original", command: ":", workingDirectoryPath: persistence.fileURL.deletingLastPathComponent().path,
                                  launchMode: .temporary, environment: [], createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        try persistence.save(RunnerLibrary(tasks: [original]))
        var history = RunnerHistory()
        history.record(RunnerRun(taskID: original.id, startedAt: original.createdAt, finishedAt: original.createdAt.addingTimeInterval(1),
                                 exitCode: 0, result: .completed))
        try JSONEncoder().encode(history).write(to: persistence.historyURL)
        let store = RunnerStore(persistence: persistence)
        XCTAssertEqual(store.history, history)

        // Force rename to fail deterministically, without changing permissions or touching user files.
        let backup = persistence.fileURL.appendingPathExtension("original")
        try FileManager.default.moveItem(at: persistence.fileURL, to: backup)
        try FileManager.default.createDirectory(at: persistence.fileURL, withIntermediateDirectories: false)
        var edited = original
        edited.name = "Edited"
        edited.launchMode = .background
        XCTAssertThrowsError(try store.saveTask(edited, editing: true))
        XCTAssertEqual(store.tasks, [original])
        store.delete(original.id)
        XCTAssertNotNil(store.presentedError)
        XCTAssertEqual(store.tasks, [original])
        XCTAssertNotNil(store.snapshots[original.id])
        XCTAssertEqual(store.history, history)
        XCTAssertEqual(try RunnerHistory.load(from: persistence.historyURL, taskIDs: [original.id]), history)
    }
}
