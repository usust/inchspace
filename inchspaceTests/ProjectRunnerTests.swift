import XCTest
@testable import inchspace

extension XCTestCase {
    @MainActor func projectRunnerFixture(_ modes: [RunnerLaunchMode] = [.temporary]) throws -> RunnerStore {
        let root = URL.temporaryDirectory.appending(path: "ProjectRunner-\(UUID())", directoryHint: .isDirectory)
        let persistence = RunnerPersistence(fileURL: root.appending(path: "runner.json"))
        let tasks = modes.enumerated().map { index, mode in
            RunnerTask(name: "Service \(index)", command: "exec /bin/sleep 10", workingDirectoryPath: root.path,
                       launchMode: mode, environment: [.init(key: "HOME", value: root.path), .init(key: "ZDOTDIR", value: root.path)])
        }
        // Seeding the library avoids registering a login item for the login-mode fixture.
        try persistence.save(RunnerLibrary(tasks: tasks))
        let store = RunnerStore(persistence: persistence, terminationGrace: .milliseconds(250))
        addTeardownBlock { @MainActor in
            for task in store.tasks { store.stop(task.id) }
            let deadline = ContinuousClock.now + .seconds(3)
            while store.snapshots.values.contains(where: { $0.pid != nil }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(store.snapshots.values.allSatisfy { $0.pid == nil })
            try FileManager.default.removeItem(at: root)
        }
        return store
    }
}

@MainActor
final class ProjectRunnerTests: XCTestCase {
    func testProjectStopWaitsForItsPausedAndBackgroundServicesOnly() async throws {
        let runner = try projectRunnerFixture([.temporary, .background, .login, .temporary])
        let tasks = runner.tasks, project = UUID(), other = UUID()
        try runner.startForProject(tasks[1], projectID: project)
        try runner.startForProject(tasks[0], projectID: project)
        try runner.startForProject(tasks[2], projectID: other)
        try runner.startApproved(tasks[3].id)
        runner.togglePause(tasks[0].id)
        XCTAssertEqual(runner.snapshots[tasks[0].id]?.state, .paused)

        let runs = runner.projectRuns(for: project)
        XCTAssertEqual(runs.map(\.taskID), tasks.prefix(2).map(\.id))
        XCTAssertEqual(runs.map(\.launchMode), [.temporary, .background])
        let others = runner.projectRuns(for: other)
        XCTAssertEqual(others.map(\.taskID), [tasks[2].id])
        let stopped = await runner.stopProjectRuns(runs + others, projectID: project)
        XCTAssertTrue(stopped)
        XCTAssertTrue(runner.projectRuns(for: project).isEmpty)
        for run in runs {
            XCTAssertNil(runner.snapshots[run.taskID]?.pid)
            XCTAssertEqual(runner.history.runs(run.taskID).map(\.result), [.stopped])
        }
        XCTAssertEqual(runner.projectRuns(for: other), others)
        XCTAssertEqual(runner.runningCount, 2)
    }

    func testReviewCannotStopANewRunEvenForTheSameProjectAndTask() async throws {
        let runner = try projectRunnerFixture(), task = runner.tasks[0], project = UUID()
        try runner.startForProject(task, projectID: project)
        let first = runner.projectRuns(for: project)
        let timedOut = await runner.stopProjectRuns(first, projectID: project, timeout: .zero)
        XCTAssertFalse(timedOut)
        XCTAssertEqual(runner.projectRuns(for: project), first)
        let stopped = await runner.stopProjectRuns(first, projectID: project)
        XCTAssertTrue(stopped)

        try runner.startForProject(task, projectID: project)
        let second = runner.projectRuns(for: project)
        XCTAssertNotEqual(first.first?.id, second.first?.id)
        let stale = await runner.stopProjectRuns(first, projectID: project)
        XCTAssertTrue(stale)
        XCTAssertFalse(runner.isStopping(task.id))
        XCTAssertEqual(runner.projectRuns(for: project), second)
    }

    func testSeparateRestartDetachesTheTaskWithoutCancellingItsRelaunch() async throws {
        let runner = try projectRunnerFixture(), task = runner.tasks[0], project = UUID()
        try runner.startForProject(task, projectID: project)
        let runs = runner.projectRuns(for: project)
        let started = runner.snapshots[task.id]?.startedAt
        try runner.restartApproved(task.id)
        XCTAssertTrue(runner.projectRuns(for: project).isEmpty)
        let released = await runner.stopProjectRuns(runs, projectID: project)
        XCTAssertTrue(released)
        let deadline = ContinuousClock.now + .seconds(3)
        while runner.isStopping(task.id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(runner.isStopping(task.id))
        XCTAssertEqual(runner.snapshots[task.id]?.state, .running)
        XCTAssertNotEqual(runner.snapshots[task.id]?.startedAt, started)
        XCTAssertTrue(runner.projectRuns(for: project).isEmpty)
    }

    func testChangedRecipeIsRejectedAndActiveRunKeepsItsOriginalModeOnQuit() async throws {
        let runner = try projectRunnerFixture([.background]), task = runner.tasks[0], project = UUID()
        var changed = task
        changed.command = "exec /bin/sleep 5"
        XCTAssertThrowsError(try runner.startForProject(changed, projectID: project))
        XCTAssertTrue(runner.projectRuns(for: project).isEmpty)
        try runner.startForProject(task, projectID: project)
        XCTAssertThrowsError(try runner.startForProject(task, projectID: UUID()))
        changed.name = "Next launch"
        changed.launchMode = .temporary
        try runner.saveTask(changed, editing: true)
        await runner.prepareForTermination()
        let run = try XCTUnwrap(runner.projectRuns(for: project).first)
        XCTAssertEqual(run.name, task.name)
        XCTAssertEqual(run.launchMode, .background)
        XCTAssertEqual(runner.snapshots[task.id]?.state, .running)
    }
}
