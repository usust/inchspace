import XCTest
@testable import inchspace

@MainActor
final class AIChatToolExecutorTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private struct Fixture {
        let executor: AIChatToolExecutor
        let servers: ServerManager
        let terminal: TerminalManager
        let python: PythonEnvironmentStore
    }

    private func fixture(runner: (any AIChatTaskManaging)? = nil,
                         ports: @escaping @Sendable () throws -> [OccupiedPort] = { [] },
                         showTerminal: @escaping @MainActor () -> Void = {},
                         showSyncEditor: @escaping @MainActor (UUID) -> Bool = { _ in XCTFail("不应打开同步表单"); return false }) throws -> Fixture {
        let root = directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "AIChatToolExecutorTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: root)
        }
        let preferences = TerminalPreferences(defaults: defaults)
        preferences.shellOverride = "/bin/zsh"
        let terminal = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let storage = RunnerPersistence(fileURL: root.appending(path: "runner.json"))
        let serverStorage = ServerPersistence(fileURL: root.appending(path: "servers.json"), legacyPersistence: storage)
        let credentials = SSHCredentialStore(storedPassword: { _ in XCTFail("不应读取密码"); return nil },
                                             savePassword: { _, _ in XCTFail("不应保存密码") },
                                             deletePassword: { _ in XCTFail("不应删除密码") })
        let servers = ServerManager(persistence: serverStorage, credentialStore: credentials)
        let python = PythonEnvironmentStore(fileURL: root.appending(path: "python.json"))
        let executor = AIChatToolExecutor(runner: runner ?? RunnerStore(persistence: storage), servers: servers,
                                          terminal: terminal, python: python, showSyncEditor: showSyncEditor,
                                          loadPorts: ports, showTerminal: showTerminal)
        return Fixture(executor: executor, servers: servers, terminal: terminal, python: python)
    }

    private func assertNoTargets(_ tool: AIChatTool, in executor: AIChatToolExecutor,
                                 file: StaticString = #filePath, line: UInt = #line) async throws {
        let choices = try await executor.targets(for: tool)
        XCTAssertTrue(choices.isEmpty, file: file, line: line)
    }

    private func target(_ tool: AIChatTool, in executor: AIChatToolExecutor, last: Bool = false) async throws -> AIChatToolTarget {
        let targets = try await executor.targets(for: tool)
        return try XCTUnwrap(last ? targets.last : targets.first)
    }

    private func expect(_ wanted: AIChatToolError, _ executor: AIChatToolExecutor, _ action: AIChatToolAction,
                        target: AIChatToolTarget? = nil, file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            _ = try await executor.execute(action, target: target)
            XCTFail("应拒绝此调用", file: file, line: line)
        } catch let error as AIChatToolError {
            XCTAssertEqual(error, wanted, file: file, line: line)
        }
    }

    func testReadToolsUseExistingServicesAndOnlyReturnAnonymousCounts() async throws {
        let runner = RunnerStore(persistence: RunnerPersistence(fileURL: directory.appending(path: "saved.json")))
        runner.add(RunnerTask(name: "private-task", command: "private-command", workingDirectoryPath: directory.path,
                              launchMode: .temporary, environment: []))
        let fixture = try fixture(runner: runner)
        let server = makeServer(in: fixture.servers)
        _ = try makeEnvironment(in: fixture.python)
        fixture.terminal.openRemoteSession(server: server, credential: nil, jumpHost: nil)
        fixture.terminal.openLocalSession()

        for (tool, detail) in [(AIChatTool.tasks, "已停止 1"), (.servers, "未检测 1"),
                               (.environments, "1 个 Python 环境"), (.terminals, "本地 1，远程 1")] {
            try await assertNoTargets(tool, in: fixture.executor)
            let output = try await fixture.executor.execute(.init(tool: tool), target: nil)
            XCTAssertTrue(output.summary.contains(detail), output.summary)
            XCTAssertFalse(output.summary.contains("private"))
            XCTAssertFalse(output.summary.contains(directory.path))
            XCTAssertFalse(output.summary.contains(server.id.uuidString))
            XCTAssertNil(output.file)
            XCTAssertFalse(output.submitted)
        }
        XCTAssertTrue(fixture.servers.statuses.isEmpty)
        XCTAssertFalse(fixture.terminal.sessions.contains(where: \.isRunning))
    }

    func testReadFailuresAreDistinctFromEmptyStoresAndMissingSnapshots() async throws {
        let runner = TestRunner()
        let fixture = try fixture(runner: runner)
        let empty = try await fixture.executor.execute(.init(tool: .servers), target: nil)
        XCTAssertTrue(empty.summary.contains("0 个"))
        fixture.servers.presentedError = .init("private")
        fixture.python.errorMessage = "private"
        runner.presentedError = .init(SystemToolError(message: "private"))
        for tool in [AIChatTool.tasks, .servers, .environments] {
            try await expect(.unavailable, fixture.executor, .init(tool: tool))
        }
        runner.tasks = [runner.sample]
        let unknown = try await fixture.executor.execute(.init(tool: .tasks), target: nil)
        XCTAssertTrue(unknown.summary.contains("状态未知 1"))
        try await assertNoTargets(.startTask, in: fixture.executor)
        try await assertNoTargets(.taskDetail, in: fixture.executor)
    }

    func testAmbiguousSavedIDsInvalidateSelectionsBeforeDispatch() async throws {
        let runner = TestRunner()
        let task = runner.sample
        runner.tasks = [task]
        runner.snapshots[task.id] = .init(id: task.id, state: .running, pid: 1234)
        let fixture = try fixture(runner: runner)
        let server = makeServer(in: fixture.servers)
        fixture.servers.terminalConnectionHandler = { _ in XCTFail("不应发起连接") }
        let stop = try await target(.stopTask, in: fixture.executor)
        let connection = try await target(.connect, in: fixture.executor)
        runner.tasks.append(task)
        let credential = try XCTUnwrap(fixture.servers.credential(for: server))
        fixture.servers.add(server, credential: credential, password: nil)
        try await expect(.unavailable, fixture.executor, .init(tool: .stopTask), target: stop)
        try await expect(.unavailable, fixture.executor, .init(tool: .connect), target: connection)
        XCTAssertTrue(runner.actions.isEmpty)
    }

    func testTaskDetailReturnsOnlyMetricsOrExitCodeAndRejectsChangedSelections() async throws {
        let runner = TestRunner()
        let task = runner.sample
        runner.tasks = [task]
        runner.snapshots[task.id] = .init(id: task.id, state: .running, pid: 9876, cpuPercent: 12,
            memoryBytes: 5 * 1_048_576, startedAt: Date().addingTimeInterval(-60),
            logs: [.init(timestamp: Date(), message: "private-log", isError: false)],
            detectedWebURL: URL(string: "https://private.invalid"))
        let executor = try fixture(runner: runner).executor
        let action = AIChatToolAction(tool: .taskDetail)
        let target = try await self.target(.taskDetail, in: executor)
        XCTAssertEqual(target.detail, "运行中")
        try await expect(.staleTarget, executor, action)
        try await expect(.staleTarget, executor, .init(tool: .pauseTask), target: target)
        let result = try await executor.execute(action, target: target)
        XCTAssertTrue(result.summary.hasPrefix("所选任务运行中，CPU \(12.0.formatted())%，内存 5 MiB，启动至今 "), result.summary)
        XCTAssertTrue(result.summary.hasSuffix(" 秒。"))
        for hidden in ["private", "secret", "9876", task.id.uuidString] { XCTAssertFalse(result.summary.contains(hidden)) }
        XCTAssertFalse(result.submitted)
        XCTAssertNil(result.file)

        runner.snapshots[task.id] = .init(id: task.id, state: .failed, lastExitCode: 29)
        try await expect(.staleTarget, executor, action, target: target)
        let failed = try await self.target(.taskDetail, in: executor)
        let exit = try await executor.execute(action, target: failed)
        XCTAssertEqual(exit.summary, "所选任务失败，上次退出码 29。")
        runner.tasks[0].command += " changed"
        try await expect(.staleTarget, executor, action, target: failed)
        XCTAssertTrue(runner.actions.isEmpty)
    }

    func testServiceSummaryDistinguishesMissingCacheAndGroupsStatesWithoutIdentifiers() async throws {
        let runner = TestRunner()
        let executor = try fixture(runner: runner).executor
        let action = AIChatToolAction(tool: .serviceSummary)
        try await assertNoTargets(.serviceSummary, in: executor)
        let empty = try await executor.execute(action, target: nil)
        XCTAssertTrue(empty.summary.contains("没有本机服务缓存"))
        runner.localServices = [
            .init(identifier: "private-a", displayName: "private-one", kind: .launchd, state: .running, detail: "private-detail"),
            .init(identifier: "private-b", displayName: "private-two", kind: .homebrew, state: .running),
            .init(identifier: "private-c", displayName: "private-three", kind: .launchd, state: .failed)
        ]
        let summary = try await executor.execute(action, target: nil)
        XCTAssertEqual(summary.summary, "本机服务（缓存状态）共 3 个，失败 1，运行中 2。")
        XCTAssertNil(summary.file)
        XCTAssertFalse(summary.submitted)
        XCTAssertTrue(runner.actions.isEmpty)
    }

    func testPortLookupValidatesInputAndDoesNotExposeAddressesOrProcesses() async throws {
        let executor = try fixture(ports: {
            XCTAssertFalse(Thread.isMainThread)
            return [OccupiedPort(pid: 1234, process: "private", transport: "TCP", address: "127.0.0.1:8080"),
                    OccupiedPort(pid: 1234, process: "private", transport: "UDP", address: "[::1]:8080"),
                    OccupiedPort(pid: 5678, process: "other", transport: "TCP", address: "*:18080")]
        }).executor
        let occupied = try await executor.execute(.init(tool: .port, port: 8080), target: nil)
        XCTAssertEqual(occupied.summary, "本机端口 8080 已占用（TCP、UDP）。")
        let free = try await executor.execute(.init(tool: .port, port: 80), target: nil)
        XCTAssertTrue(free.summary.contains("未发现占用"))
        for value in [nil, 0, -1, 65536] as [Int?] {
            try await expect(.invalidCall, executor, .init(tool: .port, port: value))
        }
        try await expect(.invalidCall, executor, .init(tool: .openTerminal, port: 22))
    }

    func testIOErrorsDoNotCarrySensitiveDetails() async throws {
        let executor = try fixture(ports: { throw SystemToolError(message: "private-address") }).executor
        try await expect(.executionFailed, executor, .init(tool: .port, port: 80))
    }

    func testBitwardenCannotProduceOutputThroughTheGeneralExecutor() async throws {
        let executor = try fixture().executor
        try await assertNoTargets(.openBitwarden, in: executor)
        try await expect(.invalidCall, executor, .init(tool: .openBitwarden))
        try await expect(.invalidCall, executor, .init(tool: .openBitwarden, bitwardenQuery: "GitHub"))
        try await expect(.invalidCall, executor, .init(tool: .openBitwarden, port: 8080))
        try await expect(.invalidCall, executor, .init(tool: .tasks, bitwardenQuery: "GitHub"))
    }

    func testIOAndImmediateActionsHonorCancellation() async throws {
        let fixture = try fixture(ports: {
            withUnsafeCurrentTask { $0?.cancel() }
            return []
        })
        let read = Task { try await fixture.executor.execute(.init(tool: .port, port: 80), target: nil) }
        let open = Task { try await fixture.executor.execute(.init(tool: .openTerminal), target: nil) }
        open.cancel()
        for task in [read, open] {
            do { _ = try await task.value; XCTFail("取消后仍返回结果") } catch is CancellationError {}
        }
        XCTAssertTrue(fixture.terminal.sessions.isEmpty)
    }

    func testOpeningBuiltInTerminalsNeverProvidesAModelCommand() async throws {
        var navigations = 0
        let fixture = try fixture(showTerminal: { navigations += 1 })
        let env = try makeEnvironment(in: fixture.python)
        let target = try await self.target(.openPython, in: fixture.executor)
        XCTAssertEqual(target.title, env.name)
        XCTAssertTrue(target.detail.contains(env.path))
        try await expect(.staleTarget, fixture.executor, .init(tool: .openPython))
        try await expect(.staleTarget, fixture.executor, .init(tool: .openTerminal), target: target)
        XCTAssertEqual(navigations, 0)
        _ = try await fixture.executor.execute(.init(tool: .openTerminal), target: nil)
        let output = try await fixture.executor.execute(.init(tool: .openPython), target: target)
        XCTAssertTrue(output.submitted)
        XCTAssertFalse(output.summary.contains(env.name))
        XCTAssertEqual(navigations, 2)
        XCTAssertEqual(fixture.terminal.sessions.count, 2)
        XCTAssertTrue(fixture.terminal.sessions.allSatisfy { !$0.isRunning && !$0.kind.isRemote && $0.lastAICommand == nil })
        var changed = env
        changed.workingDirectory = env.path
        try fixture.python.save(changed)
        try await expect(.staleTarget, fixture.executor, .init(tool: .openPython), target: target)
        XCTAssertEqual(navigations, 2)
    }

    func testPythonValidationChecksStructureWithoutOpeningATerminalOrSharingPaths() async throws {
        let fixture = try fixture(showTerminal: { XCTFail("检查环境不应打开终端") })
        let env = try makeEnvironment(in: fixture.python)
        let executor = fixture.executor
        let action = AIChatToolAction(tool: .pythonValidate)
        let validation = try await self.target(.pythonValidate, in: executor)
        let opening = try await self.target(.openPython, in: executor)
        try await expect(.staleTarget, executor, action, target: opening)
        try await expect(.staleTarget, executor, .init(tool: .openPython), target: validation)
        let valid = try await executor.execute(action, target: validation)
        XCTAssertEqual(valid.summary, "所选 Python 环境结构和工作目录通过检查，未运行解释器。")
        try FileManager.default.removeItem(at: URL(fileURLWithPath: env.path).appending(path: "bin/activate"))
        let invalid = try await executor.execute(action, target: validation)
        XCTAssertEqual(invalid.summary, "所选 Python 环境结构或工作目录检查未通过，请在 Python 环境中检查。")
        for output in [valid, invalid] {
            XCTAssertNil(output.file)
            XCTAssertFalse(output.submitted)
        }
        try fixture.python.remove(env)
        try await expect(.staleTarget, executor, action, target: validation)
        XCTAssertTrue(fixture.terminal.sessions.isEmpty)
    }

    func testConnectionOnlyUsesExistingHandlerAndRevalidatesBothServers() async throws {
        let fixture = try fixture()
        let jump = makeServer(in: fixture.servers, name: "private-jump")
        var server = makeServer(in: fixture.servers, jump: jump.id)
        let action = AIChatToolAction(tool: .connect)
        let target = try await self.target(.connect, in: fixture.executor, last: true)
        XCTAssertTrue(target.detail.contains(jump.endpoint))
        XCTAssertTrue(target.detail.contains(server.endpoint))
        try await expect(.unavailable, fixture.executor, action, target: target)
        var requests: [UUID] = []
        fixture.servers.terminalConnectionHandler = { requests.append($0.id) }
        let result = try await fixture.executor.execute(action, target: target)
        XCTAssertTrue(result.submitted)
        XCTAssertFalse(result.summary.contains("private"))
        server.port += 1
        let credential = try XCTUnwrap(fixture.servers.credential(for: server))
        fixture.servers.update(server, credential: credential, password: nil)
        try await expect(.staleTarget, fixture.executor, action, target: target)
        let updated = try await self.target(.connect, in: fixture.executor, last: true)
        var changedJump = jump
        changedJump.host = "changed.invalid"
        let jumpCredential = try XCTUnwrap(fixture.servers.credential(for: jump))
        fixture.servers.update(changedJump, credential: jumpCredential, password: nil)
        try await expect(.staleTarget, fixture.executor, action, target: updated)
        XCTAssertEqual(requests, [server.id])
    }

    func testServerDetailOnlyReadsCachedStatusAndCannotAuthorizeConnection() async throws {
        let fixture = try fixture()
        fixture.servers.terminalConnectionHandler = { _ in XCTFail("查询缓存不应连接服务器") }
        var server = makeServer(in: fixture.servers)
        let executor = fixture.executor
        let action = AIChatToolAction(tool: .serverDetail)
        let detail = try await self.target(.serverDetail, in: executor)
        let connect = try await self.target(.connect, in: executor)
        try await expect(.staleTarget, executor, action, target: connect)
        try await expect(.staleTarget, executor, .init(tool: .connect), target: detail)
        let output = try await executor.execute(action, target: detail)
        XCTAssertEqual(output.summary, "所选服务器缓存状态为未检测，暂无资源数据。未重新检测。")
        XCTAssertNil(output.file)
        XCTAssertFalse(output.submitted)
        XCTAssertTrue(fixture.servers.statuses.isEmpty)
        server.host = "private-changed.invalid"
        let credential = try XCTUnwrap(fixture.servers.credential(for: server))
        fixture.servers.update(server, credential: credential, password: nil)
        try await expect(.staleTarget, executor, action, target: detail)
    }

    func testServerDetailRoundsValidPercentagesAndOmitsInvalidAndNonMetricFields() {
        let valid = ServerStatus(availability: .online, detectedSystem: .ubuntu, cpuPercent: 12.34,
                                 memoryPercent: 0, diskPercent: 100, checkedAt: .distantPast)
        let summary = AIChatToolExecutor.serverDetail(valid)
        XCTAssertEqual(summary.summary, "所选服务器缓存状态为在线，CPU \(12.3.formatted())%，内存 \(0.0.formatted())%，磁盘 \(100.0.formatted())%。未重新检测。")
        XCTAssertFalse(summary.submitted)
        XCTAssertNil(summary.file)
        let partial = ServerStatus(availability: .offline, cpuPercent: -1, memoryPercent: 36, diskPercent: 101)
        XCTAssertEqual(AIChatToolExecutor.serverDetail(partial).summary, "所选服务器缓存状态为离线，内存 \(36.0.formatted())%。未重新检测。")
        let invalid = ServerStatus(availability: .error, cpuPercent: .nan, memoryPercent: .infinity, diskPercent: -.infinity)
        XCTAssertEqual(AIChatToolExecutor.serverDetail(invalid).summary, "所选服务器缓存状态为检测失败，暂无资源数据。未重新检测。")
    }

    func testSyncDraftOnlySubmitsAnApprovedDirectServerToTheEditor() async throws {
        var requests: [UUID] = []
        let fixture = try fixture(showSyncEditor: { requests.append($0); return requests.count > 1 })
        fixture.servers.terminalConnectionHandler = { _ in XCTFail("新建表单不应连接服务器") }
        var direct = makeServer(in: fixture.servers, name: "private-direct")
        _ = makeServer(in: fixture.servers, name: "private-indirect", jump: direct.id)
        let executor = fixture.executor
        let action = AIChatToolAction(tool: .syncDraft)
        let drafts = try await executor.targets(for: .syncDraft)
        XCTAssertEqual(drafts.map(\.title), [direct.name])
        let draft = try XCTUnwrap(drafts.first)
        try await expect(.staleTarget, executor, action)
        for tool in [AIChatTool.connect, .serverDetail] {
            let other = try await self.target(tool, in: executor)
            try await expect(.staleTarget, executor, action, target: other)
            try await expect(.staleTarget, executor, .init(tool: tool), target: draft)
        }
        XCTAssertTrue(requests.isEmpty)
        try await expect(.unavailable, executor, action, target: draft)
        let result = try await executor.execute(action, target: draft)
        XCTAssertTrue(result.submitted)
        XCTAssertNil(result.file)
        XCTAssertEqual(result.summary, "已请求打开文件同步的新建表单，请手动选择目录并保存。尚未创建任务或传输文件。")
        direct.port += 1
        let credential = try XCTUnwrap(fixture.servers.credential(for: direct))
        fixture.servers.update(direct, credential: credential, password: nil)
        try await expect(.staleTarget, executor, action, target: draft)
        XCTAssertEqual(requests, [direct.id, direct.id])
        XCTAssertTrue(fixture.terminal.sessions.isEmpty)
        XCTAssertTrue(fixture.servers.statuses.isEmpty)
    }

    func testTaskSelectionChecksConfigurationStateProcessAndActionBeforeDispatch() async throws {
        let runner = TestRunner()
        let task = runner.sample
        runner.tasks = [task]
        runner.snapshots[task.id] = RunnerTaskSnapshot(id: task.id)
        let executor = try fixture(runner: runner).executor
        let approved = try await self.target(.startTask, in: executor)
        XCTAssertTrue(approved.detail.contains(task.workingDirectoryPath))
        XCTAssertFalse(approved.detail.contains("secret-token"))
        XCTAssertFalse(approved.detail.contains("secret-env"))
        try await assertNoTargets(.stopTask, in: executor)
        runner.tasks[0].environment[0].value += "-changed"
        try await expect(.staleTarget, executor, .init(tool: .startTask), target: approved)
        runner.tasks[0] = task
        let start = try await executor.execute(.init(tool: .startTask), target: approved)
        XCTAssertTrue(start.submitted)
        XCTAssertFalse(start.summary.contains(task.name))
        try await expect(.staleTarget, executor, .init(tool: .startTask), target: approved)
        let stop = try await self.target(.stopTask, in: executor)
        try await expect(.staleTarget, executor, .init(tool: .restartTask), target: stop)
        let running = try XCTUnwrap(runner.snapshots[task.id])
        runner.snapshots[task.id]?.pid = 4321
        try await expect(.staleTarget, executor, .init(tool: .stopTask), target: stop)
        runner.snapshots[task.id] = running
        runner.snapshots[task.id]?.startedAt = .distantPast
        try await expect(.staleTarget, executor, .init(tool: .stopTask), target: stop)
        runner.snapshots[task.id] = running
        runner.snapshots[task.id]?.state = .paused
        try await expect(.staleTarget, executor, .init(tool: .stopTask), target: stop)
        runner.snapshots[task.id] = running
        let stopped = try await executor.execute(.init(tool: .stopTask), target: stop)
        XCTAssertTrue(stopped.submitted)
        runner.snapshots[task.id] = running
        let restart = try await self.target(.restartTask, in: executor)
        let restarted = try await executor.execute(.init(tool: .restartTask), target: restart)
        XCTAssertTrue(restarted.submitted)
        XCTAssertEqual(runner.actions, [.startTask, .stopTask, .restartTask])
    }

    func testStoppingTaskRequiresFreshStopApprovalAndCannotBePausedOrRelaunched() async throws {
        let runner = TestRunner()
        let id = runner.sample.id
        runner.tasks = [runner.sample]
        runner.snapshots[id] = .init(id: id, state: .running, pid: 1234)
        let executor = try fixture(runner: runner).executor
        let old = try await target(.stopTask, in: executor)
        runner.stopping = true
        try await expect(.staleTarget, executor, .init(tool: .stopTask), target: old)
        try await assertNoTargets(.pauseTask, in: executor)
        try await assertNoTargets(.restartTask, in: executor)
        let current = try await target(.stopTask, in: executor)
        XCTAssertTrue(current.detail.contains("取消待执行的重启"))
        _ = try await executor.execute(.init(tool: .stopTask), target: current)
        XCTAssertEqual(runner.actions, [.stopTask])
        try await assertNoTargets(.startTask, in: executor)
    }

    func testPauseAndResumeRequireMatchingActionProcessAndConfirmedStateChange() async throws {
        let runner = TestRunner()
        let id = runner.sample.id
        runner.tasks = [runner.sample]
        let executor = try fixture(runner: runner).executor
        for state in [RunnerTaskState.running, .paused] {
            runner.snapshots[id] = .init(id: id, state: state)
            try await assertNoTargets(.pauseTask, in: executor)
            try await assertNoTargets(.resumeTask, in: executor)
        }
        runner.snapshots[id] = .init(id: id, state: .running, pid: 1234, startedAt: Date())
        let pause = try await self.target(.pauseTask, in: executor)
        try await assertNoTargets(.resumeTask, in: executor)
        try await expect(.staleTarget, executor, .init(tool: .resumeTask), target: pause)
        try await expect(.staleTarget, executor, .init(tool: .taskDetail), target: pause)
        runner.snapshots[id]?.pid = 4321
        try await expect(.staleTarget, executor, .init(tool: .pauseTask), target: pause)
        XCTAssertTrue(runner.actions.isEmpty)
        runner.snapshots[id]?.pid = 1234
        runner.canToggle = false
        try await expect(.executionFailed, executor, .init(tool: .pauseTask), target: pause)
        runner.canToggle = true
        let paused = try await executor.execute(.init(tool: .pauseTask), target: pause)
        XCTAssertEqual(paused.summary, "所选任务当前状态为已暂停。")
        XCTAssertFalse(paused.submitted)
        try await assertNoTargets(.pauseTask, in: executor)
        try await expect(.staleTarget, executor, .init(tool: .pauseTask), target: pause)
        let resume = try await self.target(.resumeTask, in: executor)
        try await expect(.staleTarget, executor, .init(tool: .pauseTask), target: resume)
        let resumed = try await executor.execute(.init(tool: .resumeTask), target: resume)
        XCTAssertEqual(resumed.summary, "所选任务当前状态为运行中。")
        XCTAssertFalse(resumed.submitted)
        try await expect(.staleTarget, executor, .init(tool: .resumeTask), target: resume)
        XCTAssertEqual(runner.actions, [.pauseTask, .pauseTask, .resumeTask])
    }

    func testZIPRequiresSelectionAndOnlyReturnsCountsToTheModel() async throws {
        let executor = try fixture().executor
        try await expect(.staleTarget, executor, .init(tool: .zipClean))
        try await assertNoTargets(.zipPreview, in: executor)
        let url = directory.appending(path: "private.zip")
        try Data("private".utf8).write(to: directory.appending(path: "private.txt"))
        try Data().write(to: directory.appending(path: ".DS_Store"))
        let (status, _) = try SystemToolCommand.run("/usr/bin/tar", [
            "--no-mac-metadata", "--format", "zip", "-cf", url.path, "-C", directory.path, "private.txt", ".DS_Store"
        ])
        XCTAssertEqual(status, 0)
        let original = try Data(contentsOf: url)
        let target = AIChatToolTarget.zip(try AIChatZIP(url: url))
        XCTAssertEqual(target.detail, url.path)
        let preview = try await executor.execute(.init(tool: .zipPreview), target: target)
        XCTAssertTrue(preview.summary.contains("共 2 项"))
        XCTAssertFalse(preview.summary.contains("private"))
        XCTAssertNil(preview.file)
        let clean = try await executor.execute(.init(tool: .zipClean), target: target)
        let output = try XCTUnwrap(clean.file)
        XCTAssertNotEqual(url, output)
        XCTAssertFalse(clean.summary.contains("private"))
        XCTAssertEqual(try Data(contentsOf: url), original)
        let unchanged = try await executor.execute(.init(tool: .zipClean), target: .zip(try AIChatZIP(url: output)))
        XCTAssertNil(unchanged.file)
        XCTAssertTrue(unchanged.summary.contains("未生成副本"))
        try FileManager.default.removeItem(at: url)
        try await expect(.staleTarget, executor, .init(tool: .zipClean), target: target)
    }

    private func makeServer(in manager: ServerManager, name: String = "private-server", jump: UUID? = nil) -> Server {
        let server = Server(name: name, host: "\(name).invalid", user: "private-user", credentialID: UUID(), jumpHostID: jump)
        let credential = SSHCredential(id: server.credentialID, serverID: server.id, authentication: .agent)
        manager.add(server, credential: credential, password: nil)
        return server
    }

    private func makeEnvironment(in store: PythonEnvironmentStore) throws -> PythonEnvironment {
        let root = directory.appending(path: "private-venv")
        try FileManager.default.createDirectory(at: root.appending(path: "bin"), withIntermediateDirectories: true)
        for name in ["pyvenv.cfg", "bin/activate", "bin/python"] {
            try Data().write(to: root.appending(path: name))
        }
        let environment = PythonEnvironment(name: "private-env", path: root.path, workingDirectory: directory.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: environment.pythonPath)
        try store.save(environment)
        return environment
    }
}

@MainActor
private final class TestRunner: AIChatTaskManaging {
    let sample = RunnerTask(name: "private-task", command: "TOKEN=secret-token demo", workingDirectoryPath: "/private-directory",
                            launchMode: .temporary, environment: [.init(key: "TOKEN", value: "secret-env")])
    var tasks: [RunnerTask] = []
    var snapshots: [UUID: RunnerTaskSnapshot] = [:]
    var localServices: [RunnerService] = []
    var presentedError: RunnerPresentedError?
    var actions: [AIChatTool] = []
    var canToggle = true
    var stopping = false
    func isStopping(_ id: UUID) -> Bool { stopping }

    func startApproved(_ id: UUID) throws {
        actions.append(.startTask)
        snapshots[id] = RunnerTaskSnapshot(id: id, state: .running, pid: 1234, startedAt: Date())
    }

    func stop(_ id: UUID) {
        actions.append(.stopTask)
        snapshots[id] = RunnerTaskSnapshot(id: id)
    }

    func restartApproved(_ id: UUID) throws { actions.append(.restartTask) }

    func togglePause(_ id: UUID) {
        let resume = snapshots[id]?.state == .paused
        actions.append(resume ? .resumeTask : .pauseTask)
        if canToggle { snapshots[id]?.state = resume ? .running : .paused }
    }
}
