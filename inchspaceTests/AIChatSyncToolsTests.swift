import XCTest
@testable import inchspace

@MainActor
final class AIChatSyncToolsTests: XCTestCase {
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let transfer = TestSyncTransport()
    private var libraryURL: URL { folder.appending(path: "sync.json") }

    private func fixture(enabled: Bool = false, deletes: Bool = false) throws -> (AIChatSyncTools, FileSyncTask) {
        let local = folder.appending(path: "private-files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        addTeardownBlock { [folder] in try? FileManager.default.removeItem(at: folder) }
        let credentials = SSHCredentialStore(storedPassword: { _ in XCTFail(); return nil },
                                             savePassword: { _, _ in XCTFail() }, deletePassword: { _ in XCTFail() })
        let persistence = ServerPersistence(fileURL: folder.appending(path: "servers.json"),
                                            legacyPersistence: RunnerPersistence(fileURL: folder.appending(path: "runner.json")))
        let manager = ServerManager(persistence: persistence, credentialStore: credentials)
        let server = Server(name: "private-host", host: "private-host.invalid", user: "private-user", credentialID: UUID())
        manager.add(server, credential: .init(id: server.credentialID, serverID: server.id, authentication: .agent), password: nil)
        let store = FileSyncStore(fileURL: libraryURL) { [transfer] _ in transfer }
        let task = FileSyncTask(name: "private-task", serverID: server.id, remotePath: "/private-remote", localPath: local.path,
                                localBookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: local),
                                deletesLocalFiles: deletes, enabled: enabled, lastAttempt: Date(), log: "同步失败：private-error")
        XCTAssertTrue(store.save(task))
        store.start(manager: manager)
        return (AIChatSyncTools(store: store, servers: manager), task)
    }

    private func rejected(_ tools: AIChatSyncTools, _ tool: AIChatTool, _ target: AIChatToolTarget?,
                          file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            _ = try await tools.execute(tool, target: target)
            XCTFail("失效的操作应被拒绝", file: file, line: line)
        } catch AIChatToolError.staleTarget {}
    }

    private func wait(until ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AIChatToolError.timeout
    }

    func testStatusAndDetailOnlyReturnAnonymousCountsAndStatesWithoutConnections() async throws {
        let (tools, task) = try fixture()
        let status = try await tools.execute(.syncStatus, target: nil)
        XCTAssertTrue(status.summary.contains("共 1 个任务"))
        XCTAssertTrue(status.summary.contains("最近一次失败 1 个"))
        let selection = try XCTUnwrap(tools.targets(for: .syncDetail).first)
        XCTAssertEqual(selection.title, task.name)
        XCTAssertTrue(selection.detail.contains(task.localPath))
        XCTAssertTrue(selection.detail.contains(task.remotePath))
        XCTAssertFalse(selection.detail.contains("private-error"))
        let detail = try await tools.execute(.syncDetail, target: selection)
        XCTAssertTrue(detail.summary.contains("最近一次同步失败"))
        XCTAssertTrue(detail.summary.contains("已暂停"))
        for result in [status, detail] {
            XCTAssertFalse(result.summary.contains("private"))
            XCTAssertFalse(result.summary.contains(task.id.uuidString))
            XCTAssertFalse(result.summary.contains(folder.path))
        }
        try await rejected(tools, .syncRun, selection)
        try await rejected(tools, .syncStatus, selection)
        try await rejected(tools, .syncDetail, nil)
        XCTAssertTrue(transfer.connections.isEmpty)
    }

    func testInvalidLibraryIsNotReportedAsZeroTasks() async throws {
        let (tools, _) = try fixture()
        try Data("{invalid-private".utf8).write(to: libraryURL)
        let broken = AIChatSyncTools(store: FileSyncStore(fileURL: libraryURL), servers: tools.servers)
        XCTAssertThrowsError(try broken.targets(for: .syncStatus))
        broken.store.errorMessage = nil
        XCTAssertThrowsError(try broken.targets(for: .syncRun))
        do {
            _ = try await broken.execute(.syncStatus, target: nil)
            XCTFail()
        } catch AIChatToolError.unavailable {}
    }

    func testPauseAndResumePersistScheduleAndNeverStartDeletionTasks() async throws {
        let (tools, task) = try fixture(enabled: true, deletes: true)
        XCTAssertTrue(try tools.targets(for: .syncRun).isEmpty)
        let pause = try XCTUnwrap(tools.targets(for: .syncPause).first)
        _ = try await tools.execute(.syncPause, target: pause)
        XCTAssertEqual(FileSyncStore(fileURL: libraryURL).tasks.first?.enabled, false)
        try await rejected(tools, .syncPause, pause)
        XCTAssertTrue(try tools.targets(for: .syncResume).isEmpty)
        var updated = task
        updated.enabled = false
        updated.deletesLocalFiles = false
        XCTAssertTrue(tools.store.save(updated))
        let resume = try XCTUnwrap(tools.targets(for: .syncResume).first)
        _ = try await tools.execute(.syncResume, target: resume)
        XCTAssertEqual(FileSyncStore(fileURL: libraryURL).tasks.first?.enabled, true)
        try await rejected(tools, .syncResume, resume)
        XCTAssertTrue(transfer.connections.isEmpty)
    }

    func testTaskServerAndDestinationChangesRevokeSelections() async throws {
        let (tools, task) = try fixture()
        var updated = task
        var selection = try XCTUnwrap(tools.targets(for: .syncRun).first)
        updated.excludes = "private-rule"
        XCTAssertTrue(tools.store.save(updated))
        try await rejected(tools, .syncRun, selection)
        selection = try XCTUnwrap(tools.targets(for: .syncRun).first)
        var server = try XCTUnwrap(tools.servers.servers.first)
        let credential = try XCTUnwrap(tools.servers.credential(for: server))
        server.port += 1
        tools.servers.update(server, credential: credential, password: nil)
        try await rejected(tools, .syncRun, selection)
        updated.localPath = folder.path
        XCTAssertTrue(tools.store.save(updated))
        for tool in [AIChatTool.syncRun, .syncResume] {
            try await rejected(tools, tool, XCTUnwrap(tools.targets(for: tool).first))
        }
        server.jumpHostID = UUID()
        tools.servers.update(server, credential: credential, password: nil)
        XCTAssertTrue(try tools.targets(for: .syncResume).isEmpty)
        XCTAssertTrue(try tools.targets(for: .syncRun).isEmpty)
        XCTAssertFalse(try XCTUnwrap(tools.store.tasks.first?.enabled))
        XCTAssertTrue(transfer.connections.isEmpty)
    }

    func testOneShotPullUsesExistingWorkerAndRequiresAnotherApprovalToRunAgain() async throws {
        let (tools, task) = try fixture()
        let selection = try XCTUnwrap(tools.targets(for: .syncRun).first)
        let output = try await tools.execute(.syncRun, target: selection)
        XCTAssertTrue(output.submitted)
        XCTAssertFalse(output.summary.contains("private"))
        try await wait { tools.store.running.isEmpty }
        XCTAssertEqual(transfer.connections, [task.serverID])
        XCTAssertEqual(transfer.transfers, [task.id])
        XCTAssertFalse(try XCTUnwrap(tools.store.tasks.first?.enabled))
        XCTAssertNil(tools.store.tasks.first?.approvedTarget)
        try await rejected(tools, .syncRun, selection)
        let result = try await tools.execute(.syncDetail, target: XCTUnwrap(tools.targets(for: .syncDetail).first))
        XCTAssertTrue(result.summary.contains("最近一次同步成功"))
        XCTAssertFalse(result.summary.contains("private"))
    }

    func testCancelIsBoundToOneTransferAndDoesNotPauseTheSchedule() async throws {
        let (tools, task) = try fixture(enabled: true)
        transfer.waitForCancellation = true
        func start() async throws -> AIChatToolTarget {
            _ = try await tools.execute(.syncRun, target: XCTUnwrap(tools.targets(for: .syncRun).first))
            try await wait { self.transfer.transfers.count == 1 }
            return try XCTUnwrap(tools.targets(for: .syncCancel).first)
        }
        let first = try await start()
        let cancelled = try await tools.execute(.syncCancel, target: first)
        XCTAssertTrue(cancelled.submitted)
        try await wait { tools.store.running.isEmpty }
        XCTAssertTrue(try XCTUnwrap(tools.store.tasks.first?.enabled))
        transfer.transfers = []
        let second = try await start()
        XCTAssertNotEqual(first, second)
        try await rejected(tools, .syncCancel, first)
        XCTAssertTrue(tools.store.running.contains(task.id))
        _ = try await tools.execute(.syncPause, target: XCTUnwrap(tools.targets(for: .syncPause).first))
        try await wait { tools.store.running.isEmpty }
        XCTAssertFalse(try XCTUnwrap(tools.store.tasks.first?.enabled))
    }

    func testServerChangeDuringConnectionPreventsWritingFiles() async throws {
        let (tools, _) = try fixture()
        var changed = try XCTUnwrap(tools.servers.servers.first)
        let credential = try XCTUnwrap(tools.servers.credential(for: changed))
        changed.host = "changed.invalid"
        transfer.onConnect = { [servers = tools.servers] in servers.update(changed, credential: credential, password: nil) }
        _ = try await tools.execute(.syncRun, target: XCTUnwrap(tools.targets(for: .syncRun).first))
        try await wait { tools.store.running.isEmpty }
        XCTAssertNotNil(tools.store.tasks.first?.lastFailure)
        XCTAssertTrue(transfer.transfers.isEmpty)
    }

    func testDirectoryReplacementDuringConnectionPreventsWritingFiles() async throws {
        let (tools, task) = try fixture()
        let path = URL(fileURLWithPath: task.localPath, isDirectory: true)
        transfer.onConnect = {
            try FileManager.default.moveItem(at: path, to: path.appendingPathExtension("moved"))
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        }
        _ = try await tools.execute(.syncRun, target: XCTUnwrap(tools.targets(for: .syncRun).first))
        try await wait { tools.store.running.isEmpty }
        XCTAssertEqual(transfer.connections.count, 1)
        XCTAssertNotNil(tools.store.tasks.first?.lastFailure)
        XCTAssertTrue(transfer.transfers.isEmpty)
    }

    func testAutomaticTargetSurvivesRelaunchUntilUserManuallyResavesTask() async throws {
        let (tools, task) = try fixture()
        XCTAssertFalse(try String(contentsOf: libraryURL, encoding: .utf8).contains("approvedTarget"))
        _ = try await tools.execute(.syncResume, target: XCTUnwrap(tools.targets(for: .syncResume).first))
        var saved = try XCTUnwrap(FileSyncStore(fileURL: libraryURL).tasks.first)
        XCTAssertNotNil(saved.approvedTarget)
        XCTAssertNil(saved.duplicateDraft.approvedTarget)
        XCTAssertFalse(try String(contentsOf: libraryURL, encoding: .utf8).contains("private-host"))

        // The timer is due at relaunch. Its destination is the same, but the saved server changed.
        saved.lastAttempt = .distantPast
        let copy = folder.appending(path: "reloaded.json")
        try JSONEncoder().encode([saved]).write(to: copy)
        var changed = try XCTUnwrap(tools.servers.servers.first)
        let credential = try XCTUnwrap(tools.servers.credential(for: changed))
        changed.host = "changed.invalid"
        tools.servers.update(changed, credential: credential, password: nil)
        let reloaded = FileSyncStore(fileURL: copy) { [transfer] _ in transfer }
        reloaded.start(manager: tools.servers)
        try await wait { reloaded.running.isEmpty }
        XCTAssertNotNil(reloaded.tasks.first?.lastFailure)
        XCTAssertTrue(transfer.connections.isEmpty)

        saved.remotePath = "/manually-reselected"
        XCTAssertTrue(reloaded.save(saved))
        try await wait { reloaded.running.isEmpty }
        XCTAssertNil(reloaded.tasks.first?.approvedTarget)
        XCTAssertEqual(transfer.transfers, [task.id])
    }

    func testRealtimeResumeShowsConfiguredWatcherAndStartsInitialTransfer() async throws {
        let (tools, task) = try fixture()
        var live = task
        live.realtime = FileSyncRealtimeConfiguration()
        XCTAssertTrue(tools.store.save(live))
        let resume = try XCTUnwrap(tools.targets(for: .syncResume).first)
        XCTAssertTrue(resume.detail.contains(try XCTUnwrap(live.realtime?.executable)))
        _ = try await tools.execute(.syncResume, target: resume)
        try await wait { self.transfer.transfers == [task.id] && tools.store.running.isEmpty }
        let result = try await tools.execute(.syncDetail, target: XCTUnwrap(tools.targets(for: .syncDetail).first))
        XCTAssertTrue(result.summary.contains("实时监听中"))
        XCTAssertFalse(result.summary.contains("private"))
        var changed = try XCTUnwrap(tools.servers.servers.first)
        let credential = try XCTUnwrap(tools.servers.credential(for: changed))
        changed.host = "changed.invalid"
        tools.servers.update(changed, credential: credential, password: nil)
        transfer.events?.yield(.init(protocol: 1, type: "change", message: nil))
        try await wait { tools.store.tasks.first?.lastFailure != nil && tools.store.running.isEmpty }
        XCTAssertEqual(transfer.transfers, [task.id])
        _ = try await tools.execute(.syncPause, target: XCTUnwrap(tools.targets(for: .syncPause).first))
        XCTAssertNil(tools.store.watchStatus[task.id])
        transfer.events?.finish()
    }

    private func requestTrust(_ tools: AIChatSyncTools) async throws -> PendingHostTrust {
        transfer.onConnect = {
            throw RemoteFileError.hostNotTrusted(.init(host: "private-host", algorithm: "test", fingerprint: "private-fingerprint",
                                                        keyLine: "private-key-line", changed: false))
        }
        _ = try await tools.execute(.syncRun, target: XCTUnwrap(tools.targets(for: .syncRun).first))
        try await wait { tools.store.running.isEmpty }
        XCTAssertTrue(transfer.trusted.isEmpty)
        transfer.onConnect = nil
        return try XCTUnwrap(tools.store.pendingTrust)
    }

    func testUntrustedServerRequiresManualReviewAndCannotBeRetriedThroughChat() async throws {
        let (tools, task) = try fixture()
        let request = try await requestTrust(tools)
        XCTAssertTrue(try tools.targets(for: .syncRun).isEmpty)
        XCTAssertTrue(try tools.targets(for: .syncResume).isEmpty)
        XCTAssertNil(tools.store.run(task.id))
        let result = try await tools.execute(.syncDetail, target: XCTUnwrap(tools.targets(for: .syncDetail).first))
        XCTAssertTrue(result.summary.contains("确认主机身份"))
        XCTAssertFalse(result.summary.contains("private"))
        XCTAssertTrue(transfer.transfers.isEmpty)
        var changed = try XCTUnwrap(tools.servers.servers.first)
        let credential = try XCTUnwrap(tools.servers.credential(for: changed))
        changed.port += 1
        tools.servers.update(changed, credential: credential, password: nil)
        tools.store.acceptTrust(request)
        XCTAssertTrue(transfer.trusted.isEmpty)
        XCTAssertNil(tools.store.pendingTrust)
        XCTAssertTrue(tools.store.running.isEmpty)
    }

    func testEditingTaskRevokesOutstandingHostRequest() async throws {
        let (tools, task) = try fixture()
        let request = try await requestTrust(tools)
        var changed = task
        changed.deletesLocalFiles = true
        XCTAssertTrue(tools.store.save(changed))
        XCTAssertNil(tools.store.pendingTrust)
        tools.store.acceptTrust(request)
        XCTAssertTrue(transfer.trusted.isEmpty)
        XCTAssertTrue(tools.store.running.isEmpty)
    }

    func testManualHostConfirmationKeepsTheOriginalTransferBoundThroughReconnect() async throws {
        let (tools, _) = try fixture()
        let request = try await requestTrust(tools)
        tools.store.acceptTrust(.init(host: request.host, algorithm: request.algorithm, fingerprint: request.fingerprint,
                                      keyLine: request.keyLine, changed: request.changed))
        XCTAssertTrue(transfer.trusted.isEmpty)
        XCTAssertEqual(tools.store.pendingTrust?.id, request.id)
        var changed = try XCTUnwrap(tools.servers.servers.first)
        let credential = try XCTUnwrap(tools.servers.credential(for: changed))
        changed.user = "changed"
        transfer.onConnect = { [servers = tools.servers] in servers.update(changed, credential: credential, password: nil) }
        tools.store.acceptTrust(request)
        try await wait { tools.store.running.isEmpty }
        XCTAssertEqual(transfer.trusted, [request.id])
        XCTAssertEqual(transfer.connections.count, 2)
        XCTAssertNotNil(tools.store.tasks.first?.lastFailure)
        XCTAssertTrue(transfer.transfers.isEmpty)
    }
}

@MainActor
private final class TestSyncTransport: FileSyncTransport {
    var connections: [UUID] = []
    var transfers: [UUID] = []
    var trusted: [UUID] = []
    var waitForCancellation = false
    var onConnect: (() throws -> Void)?
    var events: AsyncThrowingStream<FileSyncWatchEvent, Error>.Continuation?

    func connect(server: Server, credential: SSHCredential?) async throws -> String {
        connections.append(server.id)
        try onConnect?()
        return "private-home"
    }

    func trust(_ request: PendingHostTrust) throws { trusted.append(request.id) }

    func synchronize(_ task: FileSyncTask, to destination: URL, cancellation: CancellableProcess) async throws -> String {
        XCTAssertFalse(task.deletesLocalFiles)
        transfers.append(task.id)
        if waitForCancellation { try await Task.sleep(for: .seconds(5)) }
        return "private-transfer-log"
    }

    func watch(_ task: FileSyncTask, session: FileSyncWatchSession) throws -> AsyncThrowingStream<FileSyncWatchEvent, Error> {
        XCTAssertNotNil(task.realtime)
        return AsyncThrowingStream { continuation in
            events = continuation
            continuation.yield(.init(protocol: 1, type: "ready", message: "private-event"))
        }
    }

    func disconnect() {}
}
