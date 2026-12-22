import Darwin
import XCTest
@testable import inchspace

@MainActor
final class RunnerTests: XCTestCase {
    func testLogClearMessageAlwaysIncludesHiddenEntries() {
        let entries = ["started", "running", "ERROR"].map { RunnerLogEntry(timestamp: .now, message: $0, isError: false) }
        let filtered = RunnerLogResults(logs: entries, search: "error")
        XCTAssertEqual(filtered.entries.map(\.message), ["ERROR"])
        XCTAssertEqual(filtered.countText, "匹配 1 条，共 3 条")
        XCTAssertTrue(filtered.clearMessage.contains("全部 3 条日志，包括未匹配的 2 条"))
        let empty = RunnerLogResults(logs: entries, search: "not-found")
        XCTAssertEqual(empty.countText, "匹配 0 条，共 3 条")
        XCTAssertTrue(empty.clearMessage.contains("未匹配的 3 条"))
        let all = RunnerLogResults(logs: entries, search: "")
        XCTAssertEqual(all.countText, "共 3 条")
        XCTAssertFalse(all.clearMessage.contains("未匹配"))
    }

    func testRunnerLibraryRoundTrip() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-runner-\(UUID().uuidString).json")
        let persistence = RunnerPersistence(fileURL: fileURL)
        let task = RunnerTask(
            name: "Preview Server",
            command: "swift run",
            workingDirectoryPath: "/tmp",
            launchMode: .background,
            environment: [RunnerEnvironmentVariable(key: "PORT", value: "8080")],
            port: 8080,
            isFavorite: true
        )
        let server = RunnerServer(
            name: "Production",
            host: "10.0.0.2",
            username: "deploy",
            authentication: .sshKey,
            keyPath: "/tmp/id_ed25519"
        )
        let service = RunnerManagedService(
            identifier: "actions.runner.example",
            displayName: "Example Runner",
            kind: .launchd
        )

        try persistence.save(RunnerLibrary(tasks: [task], servers: [server], managedServices: [service]))
        let loaded = try persistence.load()

        XCTAssertEqual(loaded.tasks.count, 1)
        XCTAssertEqual(loaded.tasks.first?.id, task.id)
        XCTAssertEqual(loaded.tasks.first?.name, task.name)
        XCTAssertEqual(loaded.tasks.first?.command, task.command)
        XCTAssertEqual(loaded.tasks.first?.launchMode, .background)
        XCTAssertEqual(loaded.tasks.first?.environment, task.environment)
        XCTAssertEqual(loaded.tasks.first?.port, 8080)
        XCTAssertEqual(loaded.tasks.first?.isFavorite, true)
        XCTAssertEqual(loaded.servers, [server])
        XCTAssertEqual(loaded.managedServices, [service])
        try? FileManager.default.removeItem(at: fileURL)
    }

    func testUnreadableOrDuplicateRunnerLibraryCannotCrashOrBeOverwritten() throws {
        let url = URL.temporaryDirectory.appending(path: "runner-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let persistence = RunnerPersistence(fileURL: url)
        let task = RunnerTask(name: "test", command: "pwd", workingDirectoryPath: "/tmp", launchMode: .temporary, environment: [])
        try persistence.save(RunnerLibrary(tasks: [task, task]))
        for invalid in [try Data(contentsOf: url), Data("{".utf8)] {
            try invalid.write(to: url)
            let store = RunnerStore(persistence: persistence)
            XCTAssertNotNil(store.presentedError)
            store.presentedError = nil
            store.add(task)
            XCTAssertNotNil(store.presentedError)
            XCTAssertTrue(store.tasks.isEmpty)
            XCTAssertThrowsError(try store.saveGroup(RunnerGroupDraft(name: "test")))
            XCTAssertEqual(try Data(contentsOf: url), invalid)
        }
    }

    func testLegacyTasksAndUnknownGroupIDsRemainVisible() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let persistence = RunnerPersistence(fileURL: fileURL)
        let json = """
        {"version":1,"tasks":[{"id":"\(UUID())","name":"Legacy","command":"pwd","workingDirectoryPath":"/tmp",
            "launchMode":"temporary","environment":[],"isFavorite":false,"createdAt":"2025-03-04T00:00:00Z"}]}
        """
        try Data(json.utf8).write(to: fileURL)
        let store = RunnerStore(persistence: persistence)
        XCTAssertNil(store.presentedError)
        XCTAssertTrue(store.taskGroups.isEmpty)
        let original = try XCTUnwrap(store.tasks.first)
        XCTAssertNil(original.groupID)
        var orphan = original
        orphan.groupID = UUID()
        try persistence.save(RunnerLibrary(tasks: [orphan], taskGroups: [RunnerTaskGroup(name: "其他")]))
        let restored = RunnerStore(persistence: persistence)
        XCTAssertEqual(restored.tasks, [original])
        XCTAssertEqual(restored.taskSections(favoritesOnly: true).map(\.tasks), [[], [original]])
    }

    func testGroupEditsMoveOnlySelectedTasksAndPreserveOrderAcrossReloads() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let persistence = RunnerPersistence(fileURL: fileURL)
        let store = RunnerStore(persistence: persistence)
        let tasks = ["前端", "后端", "文档", "构建"].map {
            RunnerTask(name: $0, command: "pwd", workingDirectoryPath: "/tmp", launchMode: .temporary, environment: [])
        }
        for task in tasks { store.add(task) }
        try store.saveGroup(RunnerGroupDraft(name: "  开发  ", taskIDs: [tasks[1].id, tasks[0].id]))
        try store.saveGroup(RunnerGroupDraft(name: "发布", taskIDs: [tasks[2].id]))
        try store.saveGroup(RunnerGroupDraft(name: "预留"))
        let first = try XCTUnwrap(store.taskGroups.first)
        let second = store.taskGroups[1]
        XCTAssertEqual(first.name, "开发")
        store.toggleFavorite(tasks[1].id)
        let favorites = store.taskSections(favoritesOnly: true)
        XCTAssertEqual(favorites.map(\.title), ["开发"])
        XCTAssertEqual(favorites.first?.tasks.map(\.id), [tasks[1].id])

        var edit = RunnerGroupDraft(group: first, tasks: store.tasks)
        XCTAssertEqual(edit.taskIDs, [tasks[0].id, tasks[1].id])
        edit.name = "本地开发"
        edit.taskIDs.remove(tasks[1].id)
        edit.taskIDs.insert(tasks[2].id)
        try store.saveGroup(edit)
        XCTAssertEqual(store.taskGroups.first?.id, first.id)
        XCTAssertEqual(store.tasks.map(\.groupID), [first.id, nil, first.id, nil])
        store.moveTask(tasks[0].id, to: nil)
        store.moveTask(tasks[3].id, to: second.id)
        store.duplicate(store.tasks[2])

        let restored = RunnerStore(persistence: persistence)
        let sections = restored.taskSections(favoritesOnly: false)
        XCTAssertEqual(sections.map(\.title), ["本地开发", "发布", "预留", "未分组"])
        XCTAssertEqual(sections.map { $0.tasks.map(\.name) }, [["文档", "文档 副本"], ["构建"], [], ["前端", "后端"]])
        XCTAssertEqual(restored.taskSections(favoritesOnly: true).map(\.title), ["未分组"])
        XCTAssertEqual(restored.tasks.prefix(4).map(\.id), tasks.map(\.id))
        restored.deleteGroup(first.id)
        let saved = try persistence.load()
        XCTAssertEqual(saved.taskGroups.map(\.name), ["发布", "预留"])
        XCTAssertEqual(saved.tasks.map(\.groupID), [nil, nil, nil, second.id, nil])
    }

    func testGroupValidationAndTaskEditorSelection() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: fileURL))
        try store.saveGroup(RunnerGroupDraft(name: "Web"))
        let group = try XCTUnwrap(store.taskGroups.first)
        let request = RunnerTaskEditorRequest(task: nil, initialGroupID: group.id)
        var task = request.initialDraft
        task.name = "前端"
        task.command = "pwd"
        task.workingDirectoryPath = "/tmp"
        request.save(task, to: store)
        XCTAssertEqual(store.tasks.first?.groupID, group.id)
        for invalid in ["   \n", " 未分组 ", " web "] {
            XCTAssertThrowsError(try store.saveGroup(RunnerGroupDraft(name: invalid, taskIDs: [task.id])))
        }
        XCTAssertEqual(store.taskGroups, [group])
        let edit = RunnerTaskEditorRequest(task: task)
        var edited = edit.initialDraft
        XCTAssertEqual(edited.groupID, group.id)
        edited.groupID = nil
        edit.save(edited, to: store)
        XCTAssertEqual(store.tasks, [edited])
        store.deleteGroup(group.id)
        store.moveTask(task.id, to: group.id)
        XCTAssertNotNil(store.presentedError)
        XCTAssertNil(store.tasks.first?.groupID)
    }

    func testChangingAndDeletingGroupKeepsRunningTaskAndLogs() async throws {
        try await withStoppableTask { store, task in
            let before = try XCTUnwrap(store.snapshots[task.id])
            try store.saveGroup(RunnerGroupDraft(name: "开发", taskIDs: [task.id]))
            let group = try XCTUnwrap(store.taskGroups.first)
            XCTAssertEqual(store.tasks.first?.groupID, group.id)
            store.deleteGroup(group.id)
            XCTAssertEqual(store.tasks, [task])
            XCTAssertTrue(store.taskGroups.isEmpty)
            let after = try XCTUnwrap(store.snapshots[task.id])
            XCTAssertEqual(after.state, .running)
            XCTAssertEqual(after.pid, before.pid)
            XCTAssertEqual(after.logs.map(\.id), before.logs.map(\.id))
            XCTAssertEqual(store.runningCount, 1)
        }
    }

    func testGroupSaveFailureDoesNotPublishPartialChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let group = RunnerTaskGroup(name: "开发")
        let task = RunnerTask(name: "前端", command: "pwd", workingDirectoryPath: "/tmp",
                              launchMode: .temporary, environment: [], groupID: group.id)
        let persistence = RunnerPersistence(fileURL: root.appendingPathComponent("tasks.json"))
        try persistence.save(RunnerLibrary(tasks: [task], taskGroups: [group]))
        let store = RunnerStore(persistence: persistence)
        // A directory at the destination forces the atomic write to fail, even with full file access.
        try FileManager.default.removeItem(at: persistence.fileURL)
        try FileManager.default.createDirectory(at: persistence.fileURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.saveGroup(RunnerGroupDraft(name: "新分组", taskIDs: [task.id])))
        store.moveTask(task.id, to: nil)
        XCTAssertNotNil(store.presentedError)
        store.deleteGroup(group.id)
        XCTAssertEqual(store.taskGroups, [group])
        XCTAssertEqual(store.tasks.first?.groupID, group.id)
    }

    func testEditingTaskPreservesConfigurationAndUpdatesOriginal() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-runner-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let persistence = RunnerPersistence(fileURL: fileURL)
        let store = RunnerStore(persistence: persistence)
        let original = RunnerTask(
            name: "Preview Server",
            command: "swift run",
            workingDirectoryPath: "/tmp",
            workingDirectoryBookmark: Data([1, 2, 3]),
            launchMode: .background,
            environment: [RunnerEnvironmentVariable(key: "PORT", value: "8080")],
            port: 8080,
            isFavorite: true,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        store.add(original)
        let request = RunnerTaskEditorRequest(task: original)
        XCTAssertEqual(request.task, original)

        var draft = try XCTUnwrap(request.task)
        draft.name = "Updated Server"
        draft.command = "swift run server"
        draft.port = 9090
        XCTAssertEqual(store.tasks, [original], "Editing a draft must not change the saved task.")

        request.save(draft, to: store)

        XCTAssertEqual(store.tasks, [draft])
        XCTAssertEqual(store.tasks.first?.id, original.id)
        XCTAssertEqual(store.tasks.first?.createdAt, original.createdAt)
        XCTAssertEqual(store.tasks.first?.workingDirectoryBookmark, original.workingDirectoryBookmark)
        XCTAssertEqual(store.tasks.first?.environment, original.environment)
        XCTAssertEqual(store.tasks.first?.isFavorite, true)
        XCTAssertNotNil(store.snapshots[original.id])
        XCTAssertEqual(try persistence.load().tasks, [draft])
    }

    func testEditorRequestsHaveFreshIdentityAndSeparateCreationFromEditing() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-runner-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: fileURL))
        let task = RunnerTask(
            name: "New Task",
            command: "pwd",
            workingDirectoryPath: "/tmp",
            launchMode: .temporary,
            environment: []
        )
        let creation = RunnerTaskEditorRequest(task: nil)
        XCTAssertNil(creation.task)
        creation.save(task, to: store)
        XCTAssertEqual(store.tasks, [task])

        let edit = RunnerTaskEditorRequest(task: task)
        let reopened = RunnerTaskEditorRequest(task: task)
        let nextCreation = RunnerTaskEditorRequest(task: nil)
        XCTAssertNotEqual(edit.id, creation.id)
        XCTAssertNotEqual(edit.id, reopened.id)
        XCTAssertNotEqual(creation.id, nextCreation.id)
        XCTAssertNil(nextCreation.task)
        XCTAssertEqual(reopened.task, task)
    }

    func testLegacyServerConfigurationDefaultsToSSHKey() throws {
        let json = """
        {"name":"Legacy","host":"10.0.0.3","username":"root","port":22,"keyPath":"/tmp/id_rsa"}
        """
        let server = try JSONDecoder().decode(RunnerServer.self, from: Data(json.utf8))
        XCTAssertEqual(server.authentication, .sshKey)
    }

    func testWebAddressRecognizesLocalServerAnnouncements() {
        let examples = [
            "  ➜  Local:   \u{1B}[36mhttps://localhost:\u{1B}[1m5173\u{1B}[22m/app/?lang=zh#home\u{1B}[0m": "https://localhost:5173/app/?lang=zh#home",
            " * Running on http://0.0.0.0:8000": "http://127.0.0.1:8000",
            "Serving HTTP on :: port 8080 (http://[::]:8080/) ...": "http://[::1]:8080/",
            "Loopback: http://localhost:8080/, http://[::1]:8080/": "http://localhost:8080/",
            "  http://127.0.0.1:3000/": "http://127.0.0.1:3000/"
        ]
        for (line, expected) in examples {
            XCTAssertEqual(RunnerWebAddress.detectedURL(in: line)?.absoluteString, expected, line)
        }
        for line in ["See https://example.com/docs", "GET http://localhost:8080/api failed", "http://localhost:8080/api returned 404",
                     "Listening on tcp://localhost:6379", "Local: https://localhost.example.com/",
                     "Local: http://localhost:77777", "Local: http://localhost@elsewhere.example/"] {
            XCTAssertNil(RunnerWebAddress.detectedURL(in: line), line)
        }
    }

    func testRunningTaskUsesExplicitWebAddressOrLegacyPortBeforeDetectedURL() throws {
        var task = RunnerTask(name: "Preview", command: "start", workingDirectoryPath: "/tmp",
                              launchMode: .temporary, environment: [], port: 8080)
        var snapshot = RunnerTaskSnapshot(id: task.id, state: .running,
                                          detectedWebURL: URL(string: "http://localhost:5173"))
        XCTAssertEqual(snapshot.webURL(for: task)?.absoluteString, "http://localhost:8080")
        task.port = nil
        XCTAssertEqual(snapshot.webURL(for: task), snapshot.detectedWebURL)
        task.webURL = try XCTUnwrap(RunnerWebAddress.httpURL("https://preview.test/app/#dashboard"))
        let restored = try JSONDecoder().decode(RunnerTask.self, from: JSONEncoder().encode(task))
        XCTAssertEqual(snapshot.webURL(for: restored), task.webURL)
        for state in [RunnerTaskState.starting, .paused, .stopped, .failed] {
            snapshot.state = state
            XCTAssertNil(snapshot.webURL(for: restored))
        }
        XCTAssertNil(RunnerWebAddress.httpURL("file:///tmp/index.html"))
    }

    func testRunningTaskDetectsSplitWebAddressOnStderrAndResetsOnRestart() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: fileURL))
        var task = RunnerTask(name: "Web", command: """
            printf 'Local: https://local' >&2
            /bin/sleep 0.1
            printf 'host:5173/app/\\n' >&2
            exec /bin/sleep 10
            """, workingDirectoryPath: "/tmp", launchMode: .temporary, environment: [])
        store.add(task)
        store.start(task.id)
        defer { store.stop(task.id) }
        try await waitForRunner { store.snapshots[task.id]?.webURL(for: task)?.absoluteString == "https://localhost:5173/app/" }
        store.clearLogs(task.id)
        XCTAssertNotNil(store.snapshots[task.id]?.webURL(for: task))

        task.command = "printf 'worker-ready\\n'; exec /bin/sleep 10"
        store.update(task)
        store.restart(task.id)
        try await waitForRunner { store.snapshots[task.id]?.logs.contains { $0.message == "worker-ready" } == true }
        XCTAssertEqual(store.snapshots[task.id]?.state, .running)
        XCTAssertNil(store.snapshots[task.id]?.webURL(for: task))
    }

    func testLaunchctlRowExtractsServiceIdentifier() {
        XCTAssertEqual(
            RunnerServiceIdentifierParser.parse("672\t0\tactions.runner.usust-inchspace.MacbookProM2Max"),
            "actions.runner.usust-inchspace.MacbookProM2Max"
        )
        XCTAssertEqual(RunnerServiceIdentifierParser.parse("com.example.worker"), "com.example.worker")
        XCTAssertNil(RunnerServiceIdentifierParser.parse("   "))
    }

    func testLaunchctlGUIPrintParsesRunnerService() {
        let output = """
        gui/501 = {
            services = {
                         531      -  com.apple.syncdefaultsd
                         672      -  actions.runner.usust-inchspace.MacbookProM2Max
                           0      0  com.example.stopped
            }
            disabled services = {
                "actions.runner.usust-inchspace.MacbookProM2Max" => enabled
            }
        }
        """

        let services = LocalRunnerServiceManager.parseLaunchdDomain(output, includeAppleServices: true)
        let runner = services.first { $0.identifier == "actions.runner.usust-inchspace.MacbookProM2Max" }
        XCTAssertEqual(runner?.state, .running)
        XCTAssertEqual(runner?.detail, "PID 672")
        XCTAssertEqual(runner?.serviceName, "usust-inchspace")
        XCTAssertEqual(runner?.instanceName, "MacbookProM2Max")
        XCTAssertEqual(services.first { $0.identifier == "com.example.stopped" }?.state, .stopped)
        XCTAssertEqual(runner?.isSystemService, false)
    }

    func testLaunchctlSystemPrintMarksLaunchDaemonAsSystemService() {
        let output = """
        system = {
            services = {
                     55538      0  ddns-go
                         0      -  com.example.stopped
            }
        }
        """

        let services = LocalRunnerServiceManager.parseLaunchdDomain(
            output,
            includeAppleServices: true,
            isSystemService: true
        )
        let ddns = services.first { $0.identifier == "ddns-go" }
        XCTAssertEqual(ddns?.state, .running)
        XCTAssertEqual(ddns?.detail, "PID 55538")
        XCTAssertEqual(ddns?.isSystemService, true)
        XCTAssertEqual(ddns?.id, "launchd:system:ddns-go")
    }

    func testLaunchctlNonzeroLastExitStatusIsFailed() {
        let output = """
        gui/501 = {
            services = {
                0  78  com.example.failed
            }
        }
        """

        let services = LocalRunnerServiceManager.parseLaunchdDomain(output, includeAppleServices: true)
        XCTAssertEqual(services.first?.state, .failed)
    }

    func testOrdinaryServiceKeepsItsDisplayName() {
        let service = RunnerService(
            identifier: "com.example.worker",
            displayName: "Worker",
            kind: .launchd,
            state: .running
        )

        XCTAssertEqual(service.serviceName, "Worker")
        XCTAssertNil(service.instanceName)
    }

    func testShortTaskCapturesLogsAndExitCode() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-runner-\(UUID().uuidString).json")
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: fileURL))
        let task = RunnerTask(
            name: "Health Check",
            command: "printf 'runner-ready\\n'",
            workingDirectoryPath: "/tmp",
            launchMode: .temporary,
            environment: []
        )
        store.add(task)
        store.start(task.id)

        // A completed task must already contain its final output.
        for _ in 0..<100 {
            let snapshot = store.snapshots[task.id]
            if snapshot?.lastExitCode != nil { break }
            try await Task.sleep(for: .milliseconds(40))
        }

        XCTAssertEqual(store.snapshots[task.id]?.lastExitCode, 0)
        XCTAssertTrue(store.snapshots[task.id]?.logs.contains(where: { $0.message.contains("runner-ready") }) == true)
        try? FileManager.default.removeItem(at: fileURL)
    }

    func testManualStopPreservesExitCodeWithoutReportingFailure() async throws {
        try await withStoppableTask { store, task in
            XCTAssertFalse(store.isStopping(task.id))
            store.stop(task.id)
            XCTAssertTrue(store.isStopping(task.id))
            store.togglePause(task.id)
            XCTAssertEqual(store.snapshots[task.id]?.state, .running)
            try await self.waitForRunner { store.snapshots[task.id]?.lastExitCode != nil }

            let snapshot = try XCTUnwrap(store.snapshots[task.id])
            XCTAssertFalse(store.isStopping(task.id))
            XCTAssertEqual(snapshot.state, .stopped)
            XCTAssertEqual(snapshot.lastExitCode, 143)
            XCTAssertNil(snapshot.pid)
            XCTAssertEqual(store.runningCount, 0)
            XCTAssertEqual(snapshot.logs.last?.message, "任务已停止。")
            XCTAssertEqual(snapshot.logs.last?.isError, false)
            XCTAssertFalse(snapshot.logs.contains { $0.message.contains("任务异常结束") })
        }
    }

    func testPausingStopsReportingCPUAndRetainsResidentMemory() {
        var snapshot = RunnerTaskSnapshot(id: UUID(), state: .running, cpuPercent: 80, memoryBytes: 1024)
        snapshot.markPaused()
        XCTAssertEqual(snapshot.state, .paused)
        XCTAssertEqual(snapshot.cpuPercent, 0)
        XCTAssertEqual(snapshot.memoryBytes, 1024)
    }

    func testStopOfPausedTaskAllowsTerminationHandlerWithoutUserResume() async throws {
        try await withStoppableTask { store, task in
            store.togglePause(task.id)
            XCTAssertEqual(store.snapshots[task.id]?.state, .paused)
            store.stop(task.id)
            XCTAssertTrue(store.isStopping(task.id))
            store.togglePause(task.id)
            XCTAssertEqual(store.snapshots[task.id]?.state, .paused)
            try await self.waitForRunner { store.snapshots[task.id]?.lastExitCode != nil }
            XCTAssertEqual(store.snapshots[task.id]?.lastExitCode, 143)
            XCTAssertEqual(store.snapshots[task.id]?.state, .stopped)
            XCTAssertFalse(store.isStopping(task.id))
        }
    }

    func testStopAlsoEndsChildThatIgnoresTerminationAfterShellExits() async throws {
        try await withStoppableTask(
            command: """
            ( trap '' TERM; : > child-ready; exec /bin/sleep 8 ) &
            echo $! > child-pid
            while [[ ! -e child-ready ]]; do /bin/sleep 0.01; done
            : > stop-test-ready
            wait
            """,
            terminationGrace: .milliseconds(250)
        ) { store, task in
            let childFile = URL(fileURLWithPath: task.workingDirectoryPath).appendingPathComponent("child-pid")
            let child = try XCTUnwrap(Int32(try String(contentsOf: childFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
            let leader = try XCTUnwrap(store.snapshots[task.id]?.pid)
            XCTAssertEqual(getpgid(child), leader)
            XCTAssertNotEqual(leader, getpgrp())
            store.stop(task.id)
            try await self.waitForRunner { store.snapshots[task.id]?.state == .stopped }
            try await self.waitForRunner { kill(child, 0) == -1 && errno == ESRCH }
            XCTAssertFalse(store.isStopping(task.id))
        }
    }

    func testNormalExitDoesNotWaitForeverForInheritedOutputPipes() async throws {
        try await withStoppableTask(command: """
            /bin/sleep 3 &
            printf '最后一行'
            printf '错误输出' >&2
            : > stop-test-ready
            exit 0
            """) { store, task in
            let start = ContinuousClock.now
            try await self.waitForRunner { store.snapshots[task.id]?.lastExitCode == 0 }
            XCTAssertLessThan(start.duration(to: .now), .seconds(2))
            let snapshot = try XCTUnwrap(store.snapshots[task.id])
            XCTAssertTrue(snapshot.logs.contains { $0.message == "最后一行" && !$0.isError })
            XCTAssertTrue(snapshot.logs.contains { $0.message == "错误输出" && $0.isError })
            XCTAssertFalse(store.isStopping(task.id))
        }
    }

    func testLogReaderWaitsForSlowConsumerAndDrainsTailInOrder() async throws {
        let pipe = Pipe()
        let input = (1...30_000).map { "日志第\($0)行\n" }.joined() + "没有换行的结尾"
        let writer = Task.detached {
            defer { try? pipe.fileHandleForWriting.close() }
            try pipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        }
        var output = ""
        var consuming = false
        await RunnerLogBuffer.read(from: pipe) { batch in
            XCTAssertFalse(consuming, "每条管道应等待前一批日志消费完成")
            consuming = true
            try? await Task.sleep(for: .milliseconds(2))
            output += batch
            consuming = false
        }
        try await writer.value
        XCTAssertFalse(consuming)
        XCTAssertEqual(output.utf8.count, input.utf8.count)
        XCTAssertTrue(output == input)
    }

    func testCancelledLogReaderFlushesTailAfterInFlightBatch() async throws {
        let pipe = Pipe()
        defer { try? pipe.fileHandleForWriting.close() }
        try pipe.fileHandleForWriting.write(contentsOf: Data("首行\n末行".utf8))
        var finishFirst: CheckedContinuation<Void, Never>?
        var batches: [String] = []
        let reader = Task {
            await RunnerLogBuffer.read(from: pipe) { batch in
                if batch == "首行\n" { await withCheckedContinuation { finishFirst = $0 } }
                batches.append(batch)
            }
        }
        try await waitForRunner { finishFirst != nil }
        reader.cancel()
        finishFirst?.resume()
        await reader.value
        XCTAssertEqual(batches, ["首行\n", "末行"])
    }

    func testLongLogPreservesPartialUTF8CharactersAtChunkBoundary() {
        for scalar in ["é", "测", "😀"] {
            for split in 1..<scalar.utf8.count {
                let prefix = String(repeating: "x", count: 16 * 1024 - split)
                let input = Data((prefix + scalar + "完成\n").utf8)
                let buffer = RunnerLogBuffer()
                let first = buffer.append(input.prefix(16 * 1024))
                let second = buffer.append(input.dropFirst(16 * 1024))
                XCTAssertEqual(first, prefix)
                XCTAssertEqual(second, scalar + "完成\n")
            }
        }
    }

    func testStopCancelsApprovedRestartBeforeOldProcessExits() async throws {
        try await withStoppableTask { store, task in
            let startedAt = try XCTUnwrap(store.snapshots[task.id]?.startedAt)
            try store.restartApproved(task.id)
            XCTAssertTrue(store.isStopping(task.id))
            store.togglePause(task.id)
            XCTAssertEqual(store.snapshots[task.id]?.state, .running)
            store.stop(task.id)
            XCTAssertTrue(store.isStopping(task.id))
            try await self.waitForRunner { store.snapshots[task.id]?.lastExitCode != nil }
            XCTAssertFalse(store.isStopping(task.id))
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(store.snapshots[task.id]?.startedAt, startedAt)
            XCTAssertEqual(store.snapshots[task.id]?.state, .stopped)
        }
    }

    func testStopCancelsManualRestartAfterExitDuringDelay() async throws {
        try await withStoppableTask { store, task in
            let startedAt = try XCTUnwrap(store.snapshots[task.id]?.startedAt)
            store.restart(task.id)
            try await self.waitForRunner { store.snapshots[task.id]?.lastExitCode != nil }
            XCTAssertNil(store.snapshots[task.id]?.pid)
            XCTAssertTrue(store.isStopping(task.id))
            XCTAssertThrowsError(try store.startApproved(task.id)) { XCTAssertTrue($0 is RunnerError) }
            store.stop(task.id)
            XCTAssertFalse(store.isStopping(task.id))
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(store.snapshots[task.id]?.startedAt, startedAt)
            XCTAssertEqual(store.snapshots[task.id]?.state, .stopped)
        }
    }

    func testManualStartDuringRestartDelayOnlyLaunchesOnce() async throws {
        try await withStoppableTask { store, task in
            var updated = task
            updated.command = "printf 'manual-start\\n'"
            store.update(updated)
            try store.restartApproved(task.id)
            try await self.waitForRunner { store.snapshots[task.id]?.lastExitCode != nil }
            XCTAssertTrue(store.isStopping(task.id))
            store.start(task.id)
            XCTAssertFalse(store.isStopping(task.id))
            try await self.waitForRunner { store.snapshots[task.id]?.lastExitCode == 0 }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(store.snapshots[task.id]?.logs.filter { $0.message == "manual-start" }.count, 1)
        }
    }

    func testRestartDoesNotReportFailureOrHideNextRunFailure() async throws {
        try await withStoppableTask { store, task in
            var updated = task
            updated.command = "exit 7"
            store.update(updated)
            store.restart(task.id)
            try await self.waitForRunner { store.snapshots[task.id]?.lastExitCode == 7 }

            let snapshot = try XCTUnwrap(store.snapshots[task.id])
            XCTAssertEqual(snapshot.state, .failed)
            XCTAssertTrue(snapshot.logs.contains { $0.message == "任务已停止。" && !$0.isError })
            let failures = snapshot.logs.filter { $0.message.contains("任务异常结束") }
            XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(failures.first?.message, "任务异常结束（代码 7）。")
            XCTAssertEqual(failures.first?.isError, true)
        }
    }

    func testRestartNeverExecutesAChangedCommandUnderThePreviousConfirmation() async throws {
        try await withStoppableTask { store, task in
            store.restart(task.id)
            var changed = task
            changed.command = "exit 7"
            store.update(changed)
            try await self.waitForRunner { store.snapshots[task.id]?.lastExitCode != nil }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(store.snapshots[task.id]?.state, .stopped)
            XCTAssertEqual(store.snapshots[task.id]?.lastExitCode, 143)
            XCTAssertFalse(store.isStopping(task.id))
        }
    }

    func testApprovedStartRequiresTheBookmarkedDirectoryToMatchTheDisplayedPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID())", isDirectory: true)
        let project = root.appendingPathComponent("selected directory", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: root.appendingPathComponent("tasks.json")))
        var task = RunnerTask(name: "Approved", command: "printf 'approved-start\\n'", workingDirectoryPath: root.path,
                              workingDirectoryBookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: project),
                              launchMode: .temporary, environment: [.init(key: "ZDOTDIR", value: root.path)])
        store.add(task)
        XCTAssertThrowsError(try store.startApproved(task.id)) { XCTAssertTrue($0 is RunnerError) }
        XCTAssertNil(store.snapshots[task.id]?.pid)
        XCTAssertNil(store.snapshots[task.id]?.startedAt)
        XCTAssertThrowsError(try store.startApproved(UUID())) { XCTAssertTrue($0 is RunnerError) }

        // Ordinary starts retain the original bookmark-following behavior.
        store.start(task.id)
        try await waitForRunner { store.snapshots[task.id]?.lastExitCode != nil }
        XCTAssertEqual(store.snapshots[task.id]?.lastExitCode, 0)
        task.workingDirectoryPath = project.path + "/"
        store.update(task)
        try store.startApproved(task.id)
        try await waitForRunner { store.snapshots[task.id]?.lastExitCode != nil }
        XCTAssertEqual(store.snapshots[task.id]?.logs.filter { $0.message == "approved-start" }.count, 2)
    }

    func testApprovedStartRefusesInvalidBookmarksAndSymlinkedPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: root.appendingPathComponent("tasks.json")))
        var task = RunnerTask(name: "Invalid", command: "exit 1", workingDirectoryPath: root.path,
                              workingDirectoryBookmark: Data([1]), launchMode: .temporary, environment: [])
        store.add(task)
        XCTAssertThrowsError(try store.startApproved(task.id)) { XCTAssertTrue($0 is RunnerError) }
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        task.workingDirectoryBookmark = nil
        task.workingDirectoryPath = link.path
        store.update(task)
        XCTAssertThrowsError(try store.startApproved(task.id)) { XCTAssertTrue($0 is RunnerError) }
        XCTAssertNil(store.snapshots[task.id]?.startedAt)
    }

    func testApprovedRestartChecksDirectoryBeforeStoppingTheExistingProcess() async throws {
        try await withStoppableTask { store, task in
            let root = URL(fileURLWithPath: task.workingDirectoryPath, isDirectory: true)
            let other = root.appendingPathComponent("different", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            var changed = task
            changed.workingDirectoryBookmark = try SecurityScopedBookmarkService.makeWritableBookmark(for: other)
            store.update(changed)
            let pid = try XCTUnwrap(store.snapshots[task.id]?.pid)
            XCTAssertThrowsError(try store.restartApproved(task.id)) { XCTAssertTrue($0 is RunnerError) }
            XCTAssertEqual(store.snapshots[task.id]?.pid, pid)
            XCTAssertEqual(store.snapshots[task.id]?.state, .running)

            changed.workingDirectoryPath = other.path
            changed.command = "printf 'approved-restart\\n'"
            store.update(changed)
            try store.restartApproved(task.id)
            try await self.waitForRunner { store.snapshots[task.id]?.lastExitCode == 0 }
            XCTAssertTrue(store.snapshots[task.id]?.logs.contains { $0.message == "approved-restart" } == true)
        }
    }

    func testApprovedRestartRefusesReplacementAtTheSamePathDuringShutdown() async throws {
        try await withStoppableTask { store, task in
            let root = URL(fileURLWithPath: task.workingDirectoryPath, isDirectory: true)
            let project = root.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            var update = task
            update.workingDirectoryPath = project.path
            update.command = "printf 'unexpected-restart\\n'"
            store.update(update)
            try store.restartApproved(task.id)
            try FileManager.default.moveItem(at: project, to: root.appendingPathComponent("previous"))
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            try await self.waitForRunner { store.presentedError != nil }
            XCTAssertEqual(store.snapshots[task.id]?.state, .failed)
            XCTAssertNil(store.snapshots[task.id]?.pid)
            XCTAssertFalse(store.snapshots[task.id]?.logs.contains { $0.message == "unexpected-restart" } == true)
        }
    }

    func testExit143WithoutStopRequestStillReportsFailure() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-runner-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: fileURL))
        let task = RunnerTask(
            name: "Nonzero Exit", command: "exit 143", workingDirectoryPath: "/tmp",
            launchMode: .temporary, environment: []
        )
        store.add(task)
        store.start(task.id)
        try await waitForRunner { store.snapshots[task.id]?.lastExitCode != nil }

        XCTAssertEqual(store.snapshots[task.id]?.state, .failed)
        XCTAssertEqual(store.snapshots[task.id]?.lastExitCode, 143)
        XCTAssertEqual(store.snapshots[task.id]?.logs.last?.isError, true)
    }

    private func withStoppableTask(
        command: String = """
        trap 'exit 143' TERM
        : > stop-test-ready
        SECONDS=0
        while (( SECONDS < 10 )); do /bin/sleep 0.05; done
        """,
        terminationGrace: Duration = .seconds(5),
        _ body: (RunnerStore, RunnerTask) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: root.appendingPathComponent("tasks.json")),
                                terminationGrace: terminationGrace)
        let task = RunnerTask(
            name: "Stoppable Task",
            command: command,
            workingDirectoryPath: root.path,
            launchMode: .temporary,
            environment: [RunnerEnvironmentVariable(key: "ZDOTDIR", value: root.path)]
        )
        store.add(task)
        store.start(task.id)
        defer { store.stop(task.id) }
        try await waitForRunner {
            FileManager.default.fileExists(atPath: root.appendingPathComponent("stop-test-ready").path)
        }
        try await body(store, task)
    }

    private func waitForRunner(_ condition: () -> Bool) async throws {
        for _ in 0..<125 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTFail("Timed out waiting for runner state")
        throw NSError(domain: "RunnerTests", code: 1)
    }

    func testCommandsRunInSelectedDirectoryAfterLoginProfile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-runner-\(UUID().uuidString)")
        let directory = root.appendingPathComponent("project's folder $test")
        let profiles = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profiles, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "cd /\nexport PATH=/usr/bin:/bin\n".write(
            to: profiles.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8
        )
        let executable = directory.appendingPathComponent("runner-local-tool")
        try "#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$1\"\ncat marker.txt\n".write(
            to: executable, atomically: true, encoding: .utf8
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try "selected-directory-marker\n".write(
            to: directory.appendingPathComponent("marker.txt"), atomically: true, encoding: .utf8
        )

        let commands = [
            "runner-local-tool 'argument with spaces'",
            "./runner-local-tool 'argument with spaces'",
            "printf '%s\\n' \"$PWD\" 'argument with spaces' | cat; cat marker.txt"
        ]
        let tasks = zip(RunnerLaunchMode.allCases, commands).map { mode, command in
            RunnerTask(
                name: "Directory check \(mode.rawValue)",
                command: command,
                workingDirectoryPath: directory.path,
                launchMode: mode,
                environment: [RunnerEnvironmentVariable(key: "ZDOTDIR", value: profiles.path)]
            )
        }
        let persistence = RunnerPersistence(fileURL: root.appendingPathComponent("library.json"))
        try persistence.save(RunnerLibrary(tasks: tasks, servers: [], managedServices: []))
        let store = RunnerStore(persistence: persistence)
        for task in tasks { store.start(task.id) }
        for _ in 0..<250 {
            if tasks.allSatisfy({ store.snapshots[$0.id]?.lastExitCode != nil }) { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        for task in tasks {
            let snapshot = try XCTUnwrap(store.snapshots[task.id])
            XCTAssertEqual(snapshot.lastExitCode, 0, task.command)
            let output = snapshot.logs.map(\.message).joined(separator: "\n")
            XCTAssertTrue(output.contains(directory.resolvingSymlinksInPath().path), output)
            XCTAssertTrue(output.contains("argument with spaces"), output)
            XCTAssertTrue(output.contains("selected-directory-marker"), output)
        }
    }

    func testRapidTasksDrainBothStreamsBeforeReportingExit() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-runner-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: fileURL))
        let tasks = (0..<12).map { index in
            RunnerTask(
                name: "Quick task \(index)",
                command: "printf 'stdout-\(index)\\n'; printf 'stderr-\(index)\\n' >&2",
                workingDirectoryPath: "/tmp",
                launchMode: .temporary,
                environment: []
            )
        }
        for task in tasks {
            store.add(task)
            store.start(task.id)
        }
        var pending = Set(tasks.map(\.id))
        for _ in 0..<250 {
            for (index, task) in tasks.enumerated() where pending.contains(task.id) {
                guard let snapshot = store.snapshots[task.id], let exitCode = snapshot.lastExitCode else { continue }
                XCTAssertEqual(exitCode, 0)
                XCTAssertTrue(snapshot.logs.contains { $0.message == "stdout-\(index)" && !$0.isError })
                XCTAssertTrue(snapshot.logs.contains { $0.message == "stderr-\(index)" && $0.isError })
                pending.remove(task.id)
            }
            if pending.isEmpty { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(pending.isEmpty, "All short tasks should finish and preserve both output streams.")
    }

}
