import XCTest
@testable import inchspace

@MainActor
final class ProjectDockerLifecycleTests: XCTestCase {
    private actor Client: ProjectDockerClient {
        private var rows: [ProjectDockerContainer]
        private var events: [String] = []
        private let failStart: String?
        private var failStopOnce: String?
        private var pendingChecks: Int?
        private var onStart: (@MainActor @Sendable () -> Void)?
        private var onStop: (@MainActor @Sendable () -> Void)?
        private(set) var lists = 0

        init(_ rows: [ProjectDockerContainer], failStart: String? = nil, failStopOnce: String? = nil, pendingChecks: Int? = nil) {
            self.rows = rows
            self.failStart = failStart
            self.failStopOnce = failStopOnce
            self.pendingChecks = pendingChecks
        }

        func replace(with rows: [ProjectDockerContainer]) { self.rows = rows }
        func afterStart(_ hook: @escaping @MainActor @Sendable () -> Void) { onStart = hook }
        func beforeStop(_ hook: @escaping @MainActor @Sendable () -> Void) { onStop = hook }
        func record(_ event: String) { events.append(event) }
        func expectEvents(_ expected: [String], file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(events, expected, file: file, line: line)
        }

        func list() -> [ProjectDockerContainer] { lists += 1; return rows }

        func inspect(_ id: String) throws -> ProjectDockerContainer? {
            try Task.checkCancellation()
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return nil }
            let row = rows[index]
            if row.state == "running", row.health == "starting", let remaining = pendingChecks {
                if remaining > 0 { pendingChecks = remaining - 1; return row }
                rows[index] = .init(id: id, name: row.name, state: "running", health: "healthy", startedAt: row.startedAt)
                record("ready \(row.name)")
            }
            return rows[index]
        }

        func start(_ id: String) async throws {
            let index = try XCTUnwrap(rows.firstIndex { $0.id == id })
            let row = rows[index]
            record("start \(row.name)")
            if failStart == row.name { throw CocoaError(.fileWriteUnknown) }
            rows[index] = .init(id: id, name: row.name, state: "running", health: row.health, startedAt: "project")
            await onStart?()
        }

        func stop(_ id: String) async throws {
            await onStop?()
            try Task.checkCancellation()
            let index = try XCTUnwrap(rows.firstIndex { $0.id == id })
            let row = rows[index]
            record("stop \(row.name)")
            if failStopOnce == row.name { failStopOnce = nil; throw CocoaError(.fileWriteUnknown) }
            rows[index] = .init(id: id, name: row.name, state: "exited", health: nil, startedAt: row.startedAt)
        }
    }

    private func container(_ name: String, state: String = "exited", health: String? = nil, key: String? = nil) -> ProjectDockerContainer {
        .init(id: String(repeating: key ?? String(name.prefix(1)), count: 64), name: name, state: state, health: health, startedAt: "external")
    }

    private func fixture(_ client: Client, timeout: Duration = .zero, runner: RunnerStore? = nil) -> ProjectStore {
        let root = URL.temporaryDirectory.appending(path: "ProjectDocker-\(UUID())", directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return ProjectStore(url: root.appending(path: "projects.json"), runner: runner, dockerClient: client, readinessTimeout: timeout)
    }

    private func plan(_ names: [String], in store: ProjectStore, actions: [ProjectAction] = []) throws -> ProjectLaunchPlan {
        let refs = actions.map(\.reference)
        let project = WorkspaceProject(name: "Web", resources: refs, startup: Set(refs), dockerContainers: names)
        try store.save(project)
        return try ProjectLaunchPlan(project: project) { ref in actions.first { $0.reference == ref } }
    }

    private func command(_ name: String) -> ProjectAction {
        .run(.init(name: name, command: ":", workingDirectoryPath: "/", launchMode: .temporary, environment: []))
    }

    func testContainerOnlyProjectOwnsOnlyNewRunsAndIgnoresRepeatedRequests() async throws {
        let client = Client([container("db"), container("cache", state: "running")])
        let store = fixture(client), launch = try plan(["db", "cache"], in: store)
        for _ in 0..<2 { await store.launch(launch, resolve: { _ in nil }) { _ in XCTFail() } }
        XCTAssertEqual(store.noticeSeverity, .success)
        XCTAssertTrue(store.isRunning(launch.id))
        XCTAssertThrowsError(try store.remove(launch.id))
        let stop = try XCTUnwrap(store.stopPlan(for: launch.project))
        XCTAssertEqual(stop.containers.filter(\.willStop).map(\.use.name), ["db"])
        await store.stop(stop)
        XCTAssertEqual(store.noticeSeverity, .success)
        await store.stop(stop)
        XCTAssertFalse(store.isRunning(launch.id))
        await client.expectEvents(["start db", "stop db"])
    }

    func testSharedContainerSurvivesFirstProjectAndInvalidatesAnEarlierStopReview() async throws {
        let client = Client([container("db")]), store = fixture(client)
        let first = try plan(["db"], in: store)
        await store.launch(first, resolve: { _ in nil }) { _ in XCTFail() }
        let old = try XCTUnwrap(store.stopPlan(for: first.project))
        let second = try plan(["db"], in: store)
        await store.launch(second, resolve: { _ in nil }) { _ in XCTFail() }
        store.selectedID = first.id
        await store.stop(old)
        XCTAssertEqual(store.noticeSeverity, .warning)
        let shared = try XCTUnwrap(store.stopPlan(for: first.project))
        XCTAssertEqual(shared.containers.map(\.shared), [true])
        await store.stop(shared)
        XCTAssertEqual(store.noticeSeverity, .success)
        XCTAssertFalse(store.isRunning(first.id))
        await client.expectEvents(["start db"])
        store.selectedID = second.id
        let last = try XCTUnwrap(store.stopPlan(for: second.project))
        XCTAssertEqual(last.containers.map(\.willStop), [true])
        await store.stop(last)
        await client.expectEvents(["start db", "stop db"])
    }

    func testStopRechecksRestartedAndRecreatedInstancesAfterReview() async throws {
        let client = Client([container("db"), container("cache")]), store = fixture(client)
        let launch = try plan(["db", "cache"], in: store)
        await store.launch(launch, resolve: { _ in nil }) { _ in XCTFail() }
        let stop = try XCTUnwrap(store.stopPlan(for: launch.project))
        await client.replace(with: [container("db", state: "running"), container("cache", state: "running", key: "a")])
        await store.stop(stop)
        XCTAssertEqual(store.noticeSeverity, .warning)
        XCTAssertFalse(store.isRunning(launch.id))
        await client.expectEvents(["start db", "start cache"])
    }

    func testCommandsWaitForHealthAndStopRetriesOnlyTheFailedContainer() async throws {
        let client = Client([container("cache"), container("db", health: "starting")], failStopOnce: "cache", pendingChecks: 2)
        let store = fixture(client, timeout: .seconds(3)), actions = [command("API"), command("Web")]
        let launch = try plan(["db", "cache"], in: store, actions: actions)
        await store.launch(launch, resolve: { ref in actions.first { $0.reference == ref } }) { await client.record($0.name) }
        let stop = try XCTUnwrap(store.stopPlan(for: launch.project))
        await store.stop(stop)
        XCTAssertTrue(store.notice?.contains("cache") == true)
        XCTAssertEqual(store.noticeSeverity, .error)
        let retry = try XCTUnwrap(store.stopPlan(for: launch.project))
        XCTAssertEqual(retry.containers.map(\.use.name), ["cache"])
        await store.stop(retry)
        XCTAssertEqual(store.noticeSeverity, .success)
        XCTAssertFalse(store.isRunning(launch.id))
        await client.expectEvents(["start db", "start cache", "ready db", "API", "Web", "stop cache", "stop db", "stop cache"])
    }

    func testMissingOrPausedDependencyBlocksTheEntireBatch() async throws {
        for cache in [container("cache-2"), container("cache", state: "paused")] {
            let client = Client([container("db"), cache]), store = fixture(client)
            let launch = try plan(["db", "cache"], in: store)
            await store.launch(launch, resolve: { _ in nil }) { _ in XCTFail() }
            XCTAssertTrue(store.notice?.contains("cache") == true)
            XCTAssertEqual(store.noticeSeverity, .error)
            XCTAssertFalse(store.isRunning(launch.id))
            await client.expectEvents([])
        }
    }

    func testAutoRemoveIsNeverStartedButAnExistingRunCanBeReused() async throws {
        for state in ["created", "running"] {
            var target = container("db", state: state)
            target.autoRemove = true
            let client = Client([target]), store = fixture(client)
            let launch = try plan(["db"], in: store)
            await store.launch(launch, resolve: { _ in nil }) { _ in XCTFail() }
            if state == "created" {
                XCTAssertTrue(store.notice?.contains("--rm") == true)
                XCTAssertFalse(store.isRunning(launch.id))
            } else {
                let stop = try XCTUnwrap(store.stopPlan(for: launch.project))
                await store.stop(stop)
            }
            await client.expectEvents([])
        }
    }

    func testFailedStartKeepsFailedCleanupAvailableForRetry() async throws {
        let client = Client([container("db"), container("cache")], failStart: "cache", failStopOnce: "db")
        let store = fixture(client), action = command("API")
        let launch = try plan(["db", "cache"], in: store, actions: [action])
        await store.launch(launch, resolve: { _ in action }) { _ in XCTFail() }
        XCTAssertTrue(store.notice?.contains("cache") == true)
        XCTAssertTrue(store.notice?.contains("db") == true)
        XCTAssertEqual(store.noticeSeverity, .error)
        let retry = try XCTUnwrap(store.stopPlan(for: launch.project))
        XCTAssertEqual(retry.containers.map(\.use.name), ["db"])
        await store.stop(retry)
        XCTAssertEqual(store.noticeSeverity, .success)
        XCTAssertFalse(store.isRunning(launch.id))
        await client.expectEvents(["start db", "start cache", "stop db", "stop db"])
    }

    func testUnhealthyAndTimeoutRollBackBeforeFirstAction() async throws {
        for (health, reason) in [("starting", "超时"), ("unhealthy", "未通过健康检查")] {
            let client = Client([container("db"), container("cache", health: health)])
            let store = fixture(client), action = command("API")
            let launch = try plan(["db", "cache"], in: store, actions: [action])
            await store.launch(launch, resolve: { _ in action }) { _ in XCTFail() }
            XCTAssertTrue(store.notice?.contains(reason) == true)
            XCTAssertEqual(store.noticeSeverity, .error)
            XCTAssertFalse(store.isRunning(launch.id))
            await client.expectEvents(["start db", "start cache", "stop cache", "stop db"])
        }
    }

    func testStaleActionIsRejectedBeforeDockerAndCancellationOrChangesDuringStartReleaseTheContainer() async throws {
        for cancel in [true, false] {
            let client = Client([container("db")]), store = fixture(client)
            var action: ProjectAction? = command("API")
            let launch = try plan(["db"], in: store, actions: [try XCTUnwrap(action)])
            await store.launch(launch, resolve: { _ in nil }) { _ in XCTFail() }
            let lists = await client.lists
            XCTAssertEqual(lists, 0)
            await client.afterStart { [weak store] in
                if cancel { store?.stopLaunching() } else { action = nil }
            }
            await store.launch(launch, resolve: { _ in action }) { _ in XCTFail() }
            XCTAssertTrue(store.notice?.contains(cancel ? "取消" : ProjectError.changed.localizedDescription) == true)
            XCTAssertEqual(store.noticeSeverity, cancel ? .warning : .error)
            XCTAssertFalse(store.isRunning(launch.id))
            XCTAssertFalse(store.isBusy)
            await client.expectEvents(["start db", "stop db"])
        }
    }

    func testNavigatingAwayDuringDockerStartDoesNotCancelCleanup() async throws {
        let client = Client([container("db"), container("cache")])
        let store = fixture(client), launch = try plan(["db", "cache"], in: store)
        var operation: Task<Void, Never>?
        await client.afterStart { operation?.cancel() }
        operation = Task { await store.launch(launch, resolve: { _ in nil }) { _ in XCTFail() } }
        await operation?.value
        XCTAssertTrue(store.notice?.contains("取消") == true)
        XCTAssertEqual(store.noticeSeverity, .warning)
        XCTAssertFalse(store.isRunning(launch.id))
        await client.expectEvents(["start db", "stop db"])
    }

    func testQuitReportsADeadlineWithoutForgettingUnreleasedContainers() async throws {
        let client = Client([container("db")]), store = fixture(client)
        let launch = try plan(["db"], in: store)
        await store.launch(launch, resolve: { _ in nil }) { _ in XCTFail() }
        store.beginTermination()
        let issues = await store.finishTermination(timeout: .zero)
        XCTAssertTrue(issues.first?.contains("超时") == true)
        XCTAssertTrue(store.isRunning(launch.id))
        await client.expectEvents(["start db"])
    }

    func testPartialLaunchKeepsDependenciesUntilRunningCommandActuallyExits() async throws {
        let client = Client([container("db")]), runner = try projectRunnerFixture()
        let store = fixture(client, runner: runner), task = runner.tasks[0]
        let actions = [ProjectAction.run(task), command("Not available")]
        let launch = try plan(["db"], in: store, actions: actions)
        await store.launch(launch, resolve: { ref in actions.first { $0.reference == ref } }) { action in
            guard action == actions[0] else { throw ProjectError.unavailable }
            try runner.startForProject(task, projectID: launch.id)
        }
        XCTAssertTrue(store.notice?.contains("1/2") == true)
        XCTAssertEqual(store.noticeSeverity, .warning)
        XCTAssertNotNil(runner.snapshots[task.id]?.pid)
        var editing = launch.project
        editing.dockerContainers = []
        XCTAssertThrowsError(try store.save(editing))
        let stop = try XCTUnwrap(store.stopPlan(for: launch.project))
        XCTAssertEqual(stop.runs.map(\.taskID), [task.id])
        await client.beforeStop { XCTAssertNil(runner.snapshots[task.id]?.pid) }
        await store.stop(stop)
        XCTAssertEqual(store.noticeSeverity, .success)
        await client.expectEvents(["start db", "stop db"])
        XCTAssertFalse(store.isRunning(launch.id))
        XCTAssertNoThrow(try store.save(editing))
    }

    func testQuitReleasesTemporaryDependenciesAndPreservesThoseUsedByPersistentRuns() async throws {
        let client = Client([container("db"), container("cache"), container("backend")])
        let runner = try projectRunnerFixture([.temporary, .background, .login])
        let store = fixture(client, runner: runner)
        for (task, names) in zip(runner.tasks, [["db", "cache"], ["cache"], ["backend"]]) {
            let launch = try plan(names, in: store, actions: [.run(task)])
            await store.launch(launch, resolve: { _ in .run(task) }) { _ in
                try runner.startForProject(task, projectID: launch.id)
            }
        }
        XCTAssertNotNil(store.terminationNotice)
        store.beginTermination()
        await runner.prepareForTermination()
        let issues = await store.finishTermination()
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(runner.runningCount, 2)
        await client.expectEvents(["start db", "start cache", "start backend", "stop db"])
    }

    func testOrdinaryTaskSupportsProjectStopWithoutDocker() async throws {
        let client = Client([]), runner = try projectRunnerFixture()
        let store = fixture(client, runner: runner), task = runner.tasks[0]
        let launch = try plan([], in: store, actions: [.run(task)])
        await store.launch(launch, resolve: { _ in .run(task) }) { _ in
            try runner.startForProject(task, projectID: launch.id)
        }
        let stop = try XCTUnwrap(store.stopPlan(for: launch.project))
        XCTAssertNil(store.terminationNotice)
        await store.stop(stop)
        let lists = await client.lists
        XCTAssertEqual(lists, 0)
        await client.expectEvents([])
        XCTAssertEqual(runner.runningCount, 0)
    }

    func testQuitDoesNotInterruptManuallyRestartedBackgroundServices() async throws {
        let client = Client([container("db")]), runner = try projectRunnerFixture([.background])
        let store = fixture(client, runner: runner), task = runner.tasks[0]
        let launch = try plan(["db"], in: store, actions: [.run(task)])
        await store.launch(launch, resolve: { _ in .run(task) }) { _ in
            try runner.startForProject(task, projectID: launch.id)
        }
        try runner.restartApproved(task.id)
        XCTAssertTrue(runner.hasPersistentRun(task.id))
        XCTAssertTrue(runner.projectRuns(for: launch.id).isEmpty)
        store.beginTermination()
        await runner.prepareForTermination()
        let issues = await store.finishTermination()
        XCTAssertTrue(issues.isEmpty)
        await client.expectEvents(["start db"])
    }
}
