import Foundation
import XCTest
@testable import inchspace

@MainActor
final class PetDeveloperTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeSink(_ kinds: [PetAlertKind]) throws -> PetAlertSink {
        let suite = "PetDeveloperTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        // Feed synthetic data to each monitor. Never contact a real CLI, service, or account.
        let sink = PetAlertSink(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), factory: { _, _ in nil })
        sink.setPetVisible(true)
        for kind in kinds { sink.setEnabled(kind, true) }
        return sink
    }

    func testRunnerEditsPreserveFavoriteAndGroupingButInvalidateExecutionChanges() throws {
        let root = try directory()
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: root.appending(path: "runner.json")))
        let task = RunnerTask(name: "安装", command: "npm ci", workingDirectoryPath: root.path, launchMode: .temporary, environment: [])
        store.add(task)
        let sink = try makeSink([.dependencyInstall])
        defer { sink.setPetVisible(false) }
        store.notifyTaskEnded(task, failed: false, sink: sink)
        let notice = try XCTUnwrap(sink.notice)
        XCTAssertEqual(notice.kind, .dependencyInstall)
        XCTAssertEqual(notice.actions.map(\.title), ["查看日志"])
        store.toggleFavorite(task.id)
        XCTAssertTrue(notice.isValid())
        try store.saveGroup(.init(name: "项目", taskIDs: [task.id]))
        XCTAssertTrue(notice.isValid())
        var changed = task
        changed.command = "npm install"
        store.update(changed)
        XCTAssertFalse(notice.isValid())
        sink.pruneInvalid()
        XCTAssertNil(sink.notice)
        sink.setEnabled(.dependencyInstall, false)
        store.notifyTaskEnded(changed, failed: false, sink: sink)
        XCTAssertNil(sink.notice)
    }

    func testAutomaticSyncDistinguishesStatisticsAndUnchangedFilesFromActualChanges() {
        for output in ["", "Number of files: 3\nNumber of regular files transferred: 0\ntotal size is 1700", ".f......... unchanged", ".d         folder/"] {
            XCTAssertFalse(FileSyncStore.hasSyncChanges(output), output)
        }
        for output in [">f+++++++++ new.txt", "<f.st...... file", "cd+++++++++ folder/", "*deleting   old", ".d..t...... folder/", "deleting old"] {
            XCTAssertTrue(FileSyncStore.hasSyncChanges("log\n" + output + "\nNumber of files: 1"), output)
        }
    }

    func testOnlySingleRecognizedInstallCommandsMatch() {
        for command in [" npm ci ", "pnpm i", "yarn", "bun add react", "/usr/bin/pip3 install -r requirements.txt", "uv sync", "python3 -m pip install name", "go mod download", "swift package resolve"] {
            XCTAssertTrue(PetDeveloperSignals.isDependencyInstall(command), command)
        }
        for command in ["echo npm install", "npm run build", "npm install && echo ok", "pip install x\nfalse", "uv sync --dry-run", "pip install --help", "python -m pip list"] {
            XCTAssertFalse(PetDeveloperSignals.isDependencyInstall(command), command)
        }
    }

    func testPortConflictRequiresAnExplicitErrorAndValidPort() {
        XCTAssertEqual(PetDeveloperSignals.portConflict("Error: listen EADDRINUSE: address already in use :::4000"), 4000)
        XCTAssertEqual(PetDeveloperSignals.portConflict("[10:35:44] bind 127.0.0.1:8080: Address already in use"), 8080)
        XCTAssertEqual(PetDeveloperSignals.portConflict("EADDRINUSE [::1]:9090"), 9090)
        XCTAssertEqual(PetDeveloperSignals.portConflict("Port 3131 is already in use."), 3131)
        XCTAssertEqual(PetDeveloperSignals.portConflict("端口 9988 已被占用"), 9988)
        XCTAssertEqual(PetDeveloperSignals.portConflict("[10:35:44] Address already in use", configured: 8222), 8222)
        XCTAssertNil(PetDeveloperSignals.portConflict("[10:35:44] Address already in use"))
        XCTAssertNil(PetDeveloperSignals.portConflict("Listening on 127.0.0.1:4000", configured: 4000))
        XCTAssertNil(PetDeveloperSignals.portConflict("Port 5000 is in use, trying another one..."))
        XCTAssertNil(PetDeveloperSignals.portConflict("EADDRINUSE 127.0.0.1:654321"))
        XCTAssertNil(PetDeveloperSignals.portConflict("Port 0 is already in use"))
    }

    func testProgressUsesTotalBytesAndNearEndAnnouncesOncePerAttempt() throws {
        let size = PetTransferTracker.largeBytes
        var upload = FileTransfer(id: UUID(), direction: .upload, source: "A", destination: "B", filename: "A", totalBytes: size,
                                  transferredBytes: size * 89 / 100, bytesPerSecond: 0, state: .transferring)
        var tracker = PetTransferTracker()
        XCTAssertTrue(tracker.nearEnd([upload]).isEmpty)
        upload.transferredBytes = size * 9 / 10
        XCTAssertEqual(tracker.nearEnd([upload]).map(\.id), [upload.id])
        XCTAssertTrue(tracker.nearEnd([upload]).isEmpty)
        upload.attemptID = UUID()
        XCTAssertEqual(tracker.nearEnd([upload]).map(\.id), [upload.id])
        var download = FileTransfer(id: UUID(), direction: .download, source: "C", destination: "D", filename: "C", totalBytes: size * 3,
                                    transferredBytes: size * 3 / 10, bytesPerSecond: 0, state: .transferring)
        let summary = try XCTUnwrap(PetTransferTracker.summary([upload, download]))
        XCTAssertEqual(try XCTUnwrap(summary.fraction), 0.3, accuracy: 0.0001)
        download.totalBytes = 0
        XCTAssertNil(PetTransferTracker.summary([upload, download])?.fraction)
        XCTAssertNil(PetTransferTracker.summary([]))
        upload.transferredBytes = size
        XCTAssertTrue(tracker.nearEnd([upload]).isEmpty)
        upload.attemptID = UUID()
        upload.totalBytes = 99
        upload.transferredBytes = 98
        XCTAssertTrue(tracker.nearEnd([upload]).isEmpty)
    }

    func testExternalTargetsMustBeExplicitAndValidatedBeforePolling() throws {
        let kinds: [PetAlertKind] = [.git, .githubActions, .docker]
        let sink = try makeSink(kinds)
        defer { sink.setPetVisible(false) }
        for kind in kinds {
            let monitor = PetDeveloperMonitor(kind: kind, sink: sink)
            monitor.start()
            XCTAssertNotNil(sink.statuses[kind])
            XCTAssertNil(sink.notice)
            monitor.stop()
            sink.setEnabled(kind, false)
            XCTAssertNil(sink.statuses[kind])
        }
        XCTAssertEqual(PetDeveloperTarget.named(.docker, value: "demo-api_1"), .docker("demo-api_1"))
        XCTAssertEqual(PetDeveloperTarget.named(.githubActions, value: "demo-team/app.core"), .actions("demo-team/app.core"))
        for input in ["--help", "repo/../api", "https://github.com/demo/app", "demo/app?x", "name\nteam", "team;echo", "", "../repo"] {
            XCTAssertNil(PetDeveloperTarget.named(.githubActions, value: input))
            XCTAssertNil(PetDeveloperTarget.named(.docker, value: input))
        }
    }
}

extension PetDeveloperTests {
    func testGitOnlyAlertsOnNewChangesAndClearsWhenClean() throws {
        let sink = try makeSink([.git])
        defer { sink.setPetVisible(false) }
        let folder = try directory()
        let bookmark = Data("test-bookmark".utf8)
        let target = PetDeveloperTarget.git(bookmark)
        sink.defaults.set(bookmark, forKey: PetDeveloperTarget.key(.git))
        let monitor = PetDeveloperMonitor(kind: .git, sink: sink)
        monitor.accept(.git(folder, dirty: false), target: target)
        XCTAssertNil(sink.notice)
        monitor.accept(.git(folder, dirty: true), target: target)
        let first = try XCTUnwrap(sink.notice)
        XCTAssertEqual(first.detail, folder.lastPathComponent)
        XCTAssertEqual(first.actions.map(\.title), ["打开项目", "打开终端"])
        sink.respond(to: first.id)
        monitor.accept(.git(folder, dirty: true), target: target)
        XCTAssertNil(sink.notice)
        monitor.accept(.git(folder, dirty: false), target: target)
        XCTAssertFalse(first.isValid())
        monitor.accept(.git(folder, dirty: true), target: .git(Data("replaced".utf8)))
        XCTAssertNil(sink.notice)
        monitor.accept(.git(folder, dirty: true), target: target)
        XCTAssertNotNil(sink.notice)
        sink.setEnabled(.git, false)
        XCTAssertNil(sink.notice)
    }

    func testDockerIgnoresExistingAndCleanStopsThenInvalidatesOnRecovery() throws {
        let sink = try makeSink([.docker])
        defer { sink.setPetVisible(false) }
        let target = PetDeveloperTarget.docker("demo")
        sink.defaults.set("demo", forKey: PetDeveloperTarget.key(.docker))
        let monitor = PetDeveloperMonitor(kind: .docker, sink: sink)
        func feed(_ line: String) throws {
            let state = try PetContainerState(Data(line.utf8), name: "demo")
            monitor.accept(.docker(state), target: target)
        }
        XCTAssertThrowsError(try feed("/other\texited\t137\ttrue\t2026-12-01T01:01:01Z"))
        try feed("/demo\texited\t2\tfalse\t2026-12-01T01:01:01Z")
        try feed("/demo\trunning\t0\tfalse\t2026-12-01T01:01:02Z")
        try feed("/demo\texited\t0\tfalse\t2026-12-01T01:01:03Z")
        XCTAssertNil(sink.notice)
        let oom = "/demo\texited\t137\ttrue\t2026-12-01T01:01:04Z\n"
        try feed(oom)
        let notice = try XCTUnwrap(sink.notice)
        XCTAssertEqual(notice.kind, .docker)
        XCTAssertTrue(notice.detail.contains("内存不足"))
        sink.respond(to: notice.id)
        try feed(oom)
        XCTAssertNil(sink.notice)
        try feed("/demo\trunning\t0\tfalse\t2026-12-01T01:01:04Z")
        XCTAssertFalse(notice.isValid())
    }

    func testActionsSkipsHistoryAndRecognizesRerunsWithoutDisplayingWorkflowContent() throws {
        let sink = try makeSink([.githubActions])
        defer { sink.setPetVisible(false) }
        let target = PetDeveloperTarget.actions("demo/project")
        sink.defaults.set("demo/project", forKey: PetDeveloperTarget.key(.githubActions))
        let monitor = PetDeveloperMonitor(kind: .githubActions, sink: sink)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func feed(_ runs: String) throws {
            let list = try decoder.decode([PetWorkflowRun].self, from: Data(runs.utf8))
            monitor.accept(.actions(list), target: target)
        }
        let initial = #"[{"databaseId":10,"attempt":1,"status":"completed","conclusion":"success","updatedAt":"2020-01-01T00:00:00Z"},{"databaseId":11,"attempt":1,"status":"in_progress","updatedAt":"2020-01-01T00:00:00Z"}]"#
        try feed(initial)
        XCTAssertNil(sink.notice)
        let finished = #"[{"databaseId":11,"attempt":1,"status":"completed","conclusion":"failure","displayTitle":"private","updatedAt":"2020-01-01T00:00:01Z"}]"#
        try feed(finished)
        let notice = try XCTUnwrap(sink.notice)
        XCTAssertEqual(notice.kind, .githubActions)
        XCTAssertEqual(notice.mood, .failure)
        XCTAssertFalse(notice.detail.contains("private"))
        XCTAssertEqual(notice.actions.map(\.title), ["查看运行"])
        sink.respond(to: notice.id)
        try feed(finished)
        XCTAssertNil(sink.notice)
        try feed(#"[{"databaseId":11,"attempt":2,"status":"completed","conclusion":"success","updatedAt":"2099-01-01T00:00:00Z"}]"#)
        XCTAssertEqual(sink.notice?.mood, .success)
        sink.respond(to: try XCTUnwrap(sink.notice).id)
        try feed("[]")
        try feed(#"[{"databaseId":11,"attempt":2,"status":"completed","conclusion":"success","updatedAt":"2099-01-01T00:00:00Z"}]"#)
        XCTAssertNil(sink.notice)
    }

    private final class EmptyKeys: TerminalAIKeyStore {
        func apiKey(account: String) throws -> String { "" }
        func saveAPIKey(_ key: String, account: String) throws { XCTFail("Unexpected credential write") }
        func deleteAPIKey(account: String) throws { XCTFail("Unexpected credential deletion") }
    }

    func testAIActivityAndApprovalAreIndependentAndNeverAuthorizeFromTheBubble() async throws {
        let sink = try makeSink([.aiApproval, .aiActivity])
        defer { sink.setPetVisible(false) }
        let fileURL = try directory().appending(path: "demo.sqlite")
        let store = AIChatStore(database: AIChatPersistence(fileURL: fileURL))
        await store.start(settings: TerminalAISettings(defaults: sink.defaults, keyStore: EmptyKeys()))
        let chat = try XCTUnwrap(store.selected)
        let message = AIChatMessage(sequence: 1, role: .assistant, content: "private")
        let request = AIChatGeneration(conversationID: chat.id, messageID: message.id)
        chat.info.messageCount = 1
        chat.info.isGenerating = true
        chat.messages.append(message)
        chat.generation = request
        store.newChat()
        XCTAssertFalse(store.selected === chat)
        let sources = PetTaskSources()
        sources.attach(servers: nil, files: nil, chat: store)
        let activity = sources.observe(kind: .aiActivity, sink: sink)
        let approvals = sources.observe(kind: .aiApproval, sink: sink)
        defer { activity?.cancel(); approvals?.cancel() }
        XCTAssertEqual(sink.activity?.mood, .thinking)
        request.setPetPhase(.executing, in: chat)
        sources.aiChanged(chat)
        XCTAssertEqual(sink.activity?.mood, .working)
        let model = try XCTUnwrap(AIChatModel(profile: .preset(.ollama), model: "demo"))
        let card = AIChatApproval(request: request, recordID: UUID(), action: .init(tool: .syncRun), model: model, preview: "private result")
        chat.approval = card
        request.setPetPhase(.waiting, in: chat)
        sources.aiChanged(chat)
        let notice = try XCTUnwrap(sink.notice)
        XCTAssertEqual(notice.kind, .aiApproval)
        XCTAssertEqual(notice.actions.map(\.title), ["去核对"])
        XCTAssertFalse((notice.title + notice.detail).contains("private"))
        XCTAssertEqual(sink.activity?.mood, .approval)
        sink.setEnabled(.aiActivity, false)
        XCTAssertNil(sink.activity)
        XCTAssertTrue(chat.approval === card)
        sources.aiChanged(chat)
        sink.respond(to: notice.id)
        XCTAssertNil(sink.notice)
        XCTAssertTrue(chat.approval === card)
        chat.approval = nil
        chat.generation = nil
        sources.aiChanged(chat)
        XCTAssertFalse(notice.isValid())
        XCTAssertNil(sink.activity)
        await store.prepareForTermination()
    }

    func testServerStatusReflectsBootstrapWithoutStartingAnyRemoteProbe() async throws {
        let root = try directory()
        let sink = try makeSink([.servers])
        defer { sink.setPetVisible(false) }
        let sources = PetTaskSources()
        XCTAssertNil(sources.observe(kind: .servers, sink: sink))
        XCTAssertNotNil(sink.statuses[.servers])
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"),
                                            legacyPersistence: RunnerPersistence(fileURL: root.appending(path: "runner.json")))
        let servers = ServerManager(persistence: persistence)
        sources.attach(servers: servers, files: nil, chat: nil)
        let observation = sources.observe(kind: .servers, sink: sink)
        defer { observation?.cancel() }
        XCTAssertTrue(servers.servers.isEmpty)
        XCTAssertFalse(servers.didBootstrap)
        XCTAssertTrue(sink.statuses[.servers]?.contains("尚未添加") == true)
        await servers.bootstrap()
        XCTAssertTrue(sink.statuses[.servers]?.contains("尚未添加") == true)
        observation?.cancel()
        let server = Server(name: "demo", host: "example.invalid", user: "demo", credentialID: UUID())
        try persistence.save(ServerLibrary(servers: [server]))
        let configured = ServerManager(persistence: persistence)
        sources.attach(servers: configured, files: nil, chat: nil)
        let configuredObservation = sources.observe(kind: .servers, sink: sink)
        defer { configuredObservation?.cancel() }
        XCTAssertFalse(configured.didBootstrap)
        XCTAssertTrue(sink.statuses[.servers]?.contains("页面") == true)
        XCTAssertNil(sink.notice)
    }
}

extension PetDeveloperTests {
    private actor PollingProbe {
        private(set) var targets: [PetDeveloperTarget] = []
        private(set) var cancelled = false
        func read(_ target: PetDeveloperTarget) async throws -> PetDeveloperSample {
            targets.append(target)
            do { try await Task.sleep(for: .seconds(20)) }
            catch { cancelled = true; throw error }
            return .actions([])
        }
    }

    func testDisablingExternalSourceCancelsInFlightWork() async throws {
        let suite = "PetDeveloperTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let probe = PollingProbe()
        let sink = PetAlertSink(defaults: defaults, factory: { kind, sink in
            PetDeveloperMonitor(kind: kind, sink: sink) { try await probe.read($0) }
        })
        defaults.set("team/demo", forKey: PetDeveloperTarget.key(.githubActions))
        sink.setEnabled(.githubActions, true)
        let hidden = await probe.targets
        XCTAssertTrue(hidden.isEmpty)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        for _ in 0..<100 {
            if await !probe.targets.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await probe.targets
        XCTAssertEqual(started, [.actions("team/demo")])
        sink.setEnabled(.githubActions, false)
        for _ in 0..<100 {
            if await probe.cancelled { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let cancelled = await probe.cancelled
        XCTAssertTrue(cancelled)
        XCTAssertNil(sink.statuses[.githubActions])
        XCTAssertNil(sink.notice)
    }

    private final class MockSync: FileSyncTransport {
        var output = "Number of files: 0"
        var failure: Error?
        func connect(server: Server, credential: SSHCredential?) async throws -> String { "/" }
        func trust(_ request: PendingHostTrust) throws { XCTFail("Unexpected trust action") }
        func synchronize(_ task: FileSyncTask, to destination: URL, cancellation: CancellableProcess) async throws -> String {
            if let failure { throw failure }
            return output
        }
        func watch(_ task: FileSyncTask, session: FileSyncWatchSession) throws -> AsyncThrowingStream<FileSyncWatchEvent, Error> {
            XCTFail("Unexpected watcher")
            throw CancellationError()
        }
        func disconnect() {}
    }

    func testSyncWithMockTransportSuppressesRepeatedErrorsAndNotifiesRecoveryAndManualRuns() async throws {
        let root = try directory()
        let sink = try makeSink([.fileSync])
        defer { sink.setPetVisible(false) }
        let server = Server(name: "demo", host: "example.invalid", user: "demo", credentialID: UUID())
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"),
                                            legacyPersistence: RunnerPersistence(fileURL: root.appending(path: "runner.json")))
        try persistence.save(ServerLibrary(servers: [server]))
        let manager = ServerManager(persistence: persistence)
        let transport = MockSync()
        let store = FileSyncStore(fileURL: root.appending(path: "sync.json"), alerts: sink) { _ in transport }
        let task = FileSyncTask(name: "demo", serverID: server.id, remotePath: "/demo", localPath: root.path,
                                localBookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: root), enabled: false)
        XCTAssertTrue(store.save(task))
        store.start(manager: manager)
        func run(automatic: Bool = true) async throws {
            let worker = try XCTUnwrap(store.run(task.id, automatic: automatic))
            do { try await worker.value } catch { if transport.failure == nil { throw error } }
        }
        try await run()
        XCTAssertNil(sink.notice)
        transport.failure = CocoaError(.fileReadUnknown)
        try await run()
        XCTAssertEqual(sink.notice?.title, "文件同步失败")
        sink.respond(to: try XCTUnwrap(sink.notice).id)
        try await run()
        XCTAssertNil(sink.notice)
        transport.failure = nil
        try await run()
        XCTAssertEqual(sink.notice?.title, "文件同步已恢复")
        sink.respond(to: try XCTUnwrap(sink.notice).id)
        try await run(automatic: false)
        XCTAssertEqual(sink.notice?.title, "文件同步完成")
        sink.respond(to: try XCTUnwrap(sink.notice).id)
        transport.output = ">f+++++++++ demo.txt"
        try await run()
        XCTAssertEqual(sink.notice?.title, "文件同步完成")
    }

    func testTransferActivityAndNearEndExpireWhenTheConnectionChanges() async throws {
        let sink = try makeSink([.transferProgress, .transferNearEnd])
        defer { sink.setPetVisible(false) }
        sink.defaults.set(try directory().path, forKey: "remoteFiles.lastLocalPath")
        let files = RemoteFileViewModel(defaults: sink.defaults)
        let sources = PetTaskSources()
        sources.attach(servers: nil, files: files, chat: nil)
        let progress = sources.observe(kind: .transferProgress, sink: sink)
        let nearEnd = sources.observe(kind: .transferNearEnd, sink: sink)
        defer { progress?.cancel(); nearEnd?.cancel() }
        let size = PetTransferTracker.largeBytes
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        files.transfers.enqueue(direction: .upload, source: "demo", destination: "remote", totalBytes: size,
                                connectionGeneration: files.connectionGeneration, progressSize: { size * 9 / 10 }) { _ in
            for await _ in gate.stream { break }
        }
        let row = try XCTUnwrap(files.transfers.transfers.first)
        defer { files.transfers.cancel(row.id) }
        for _ in 0..<100 where sink.notice == nil { try await Task.sleep(for: .milliseconds(10)) }
        let notice = try XCTUnwrap(sink.notice)
        XCTAssertEqual(notice.kind, .transferNearEnd)
        XCTAssertEqual(notice.actions.map(\.title), ["查看传输"])
        XCTAssertEqual(sink.activity?.mood, .transfer)
        XCTAssertEqual(try XCTUnwrap(sink.activity?.fraction), 0.9, accuracy: 0.001)
        files.disconnect()
        XCTAssertNil(sink.activity)
        XCTAssertFalse(notice.isValid())
        for _ in 0..<100 where sink.notice != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(sink.notice)
    }

    func testOnlySavedPythonEnvironmentsAreReviewable() throws {
        let root = try directory()
        let sink = try makeSink([.pythonReady])
        defer { sink.setPetVisible(false) }
        let url = root.appending(path: "settings.json")
        let environment = PythonEnvironment(name: "Demo", path: root.path, workingDirectory: root.path)
        try JSONEncoder().encode([environment]).write(to: url)
        let store = PythonEnvironmentStore(fileURL: url)
        store.notifyPythonCreated(environment, sink: sink)
        let notice = try XCTUnwrap(sink.notice)
        XCTAssertEqual(notice.kind, .pythonReady)
        XCTAssertEqual(notice.actions.map(\.title), ["查看环境", "在访达中显示"])
        XCTAssertEqual(notice.detail, "Demo")
        try store.remove(environment)
        XCTAssertFalse(notice.isValid())
        sink.pruneInvalid()
        store.notifyPythonCreated(environment, sink: sink)
        XCTAssertNil(sink.notice)
    }
}
