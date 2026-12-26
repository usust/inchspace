import Darwin
import Foundation
import XCTest
@testable import inchspace

@MainActor
final class PetTaskAlertsTests: XCTestCase {
    private func directory() throws -> URL {
        let path = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path), isDirectory: true).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeSink() throws -> PetAlertSink {
        let suite = "PetTaskAlertsTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let sink = PetAlertSink(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        sink.setPetVisible(true)
        return sink
    }

    private final class EmptyKeys: TerminalAIKeyStore {
        func apiKey(account: String) throws -> String { "" }
        func saveAPIKey(_ key: String, account: String) throws { XCTFail("Unexpected credential write") }
        func deleteAPIKey(account: String) throws { XCTFail("Unexpected credential deletion") }
    }

    func testAIReplyStaysPrivateAndIsInvalidatedOnDelete() async throws {
        let sink = try makeSink()
        defer { sink.setPetVisible(false) }
        let database = AIChatPersistence(fileURL: try directory().appending(path: "conversations.sqlite"))
        let store = AIChatStore(database: database)
        await store.start(settings: TerminalAISettings(defaults: sink.defaults, keyStore: EmptyKeys()))
        let chat = try XCTUnwrap(store.selected)
        chat.info.title = "private title"
        chat.info.preview = "private response"
        store.notifyReplyReady(in: chat, sink: sink)
        XCTAssertNil(sink.notice)
        sink.setEnabled(.aiChat, true)
        store.notifyReplyReady(in: chat, sink: sink)
        let bubble = try XCTUnwrap(sink.notice)
        XCTAssertEqual(bubble.kind, .aiChat)
        XCTAssertFalse((bubble.title + bubble.detail).contains("private"))
        XCTAssertTrue(bubble.isValid())
        store.delete(chat)
        XCTAssertFalse(bubble.isValid())
        await store.prepareForTermination()
    }

    func testOnlyCompleteModelReplyQualifiesForReplyNotification() {
        let request = AIChatGeneration(conversationID: UUID(), messageID: UUID(), usesTools: true)
        let reply = AIChatMessage(sequence: 2, role: .assistant, content: "模型回答",
                                  model: "test-model", provider: "test-provider")

        XCTAssertEqual(request.replyNotification(for: reply, state: .complete), .modelReply)
        XCTAssertNil(request.replyNotification(for: reply, state: .stopped))
        XCTAssertNil(request.replyNotification(
            for: AIChatMessage(sequence: 2, role: .assistant, content: " \n", model: "test-model", provider: "test-provider"),
            state: .complete
        ))

        request.replySource = .localUndo
        XCTAssertEqual(request.replyNotification(for: reply, state: .complete), .localUndo)

        request.replySource = .localToolResult
        XCTAssertEqual(request.replyNotification(for: reply, state: .complete), .localToolResult)

        request.replySource = .model
        var submitted = reply
        submitted.toolRecords = [AIChatToolRecord(tool: .startTask, state: .submitted, summary: "已提交")]
        XCTAssertEqual(request.replyNotification(for: submitted, state: .complete), .submitted)
        submitted.toolRecords = [AIChatToolRecord(tool: .startTask, state: .interrupted, summary: "已中断")]
        XCTAssertEqual(request.replyNotification(for: submitted, state: .complete), .submitted)
        submitted.toolRecords = [AIChatToolRecord(tool: .tasks, state: .completed, summary: "已查询")]
        XCTAssertEqual(request.replyNotification(for: submitted, state: .complete), .modelReply)
    }

    func testArchivePreviewDetectsChangesEvenBeyondItsShortSample() async throws {
        let root = try directory()
        let folder = root.appending(path: "workspace", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bookmark = try SecurityScopedBookmarkService.makeWritableBookmark(for: folder)
        let service = try ArchiveService(directory: root.appending(path: "state", directoryHint: .isDirectory))
        try await service.configure(.init(folders: [ArchiveFolder(role: .workspace, url: folder, bookmark: bookmark)]))
        let scope = try await service.workspaceScope()
        for index in 0..<6 { try Data("test".utf8).write(to: folder.appending(path: "\(index).txt")) }
        let first = try await service.previewWorkspace(scope)
        let again = try await service.previewWorkspace(scope)
        XCTAssertEqual(first, again)
        XCTAssertEqual(first.newOrChanged, 6)
        XCTAssertEqual(first.sampleNames.count, 5)
        try Data("changed".utf8).write(to: folder.appending(path: "5.txt"))
        let changed = try await service.previewWorkspace(scope)
        XCTAssertEqual(first.sampleNames, changed.sampleNames)
        XCTAssertNotEqual(first, changed)
        let state = await service.snapshot()
        XCTAssertTrue(state.operations.isEmpty)
        XCTAssertTrue(state.observations.isEmpty)
    }

    func testXenOnlyAlertsOnNewLiveEventsAndNeverAcknowledgesOnDismiss() async throws {
        let sink = try makeSink()
        defer { sink.setPetVisible(false) }
        let center = XenAlertCenter(url: try directory().appending(path: "xen.json"))
        try center.save(XenAlertRule(name: "CPU", threshold: 85, duration: 5))
        let cluster = UUID()
        func sample(_ time: Double, _ value: Double) {
            center.observe(clusterID: cluster, poolUUID: "pool", samples: [
                XenMetricSample(uuid: "host", object: "host", metric: "cpu_avg", timestamp: time, value: value)
            ])
        }
        sample(10, 1)
        sample(15, 1)
        XCTAssertNil(sink.notice)
        sink.setEnabled(.xen, true)
        sample(20, 1)
        XCTAssertNil(sink.notice, "Existing incidents should never be replayed")
        sample(25, 0)
        sample(30, 1)
        sample(35, 1)
        let first = try XCTUnwrap(sink.notice)
        XCTAssertEqual(first.kind, .xen)
        XCTAssertEqual(first.actions.map(\.title), ["查看详情", "确认告警"])
        sink.respond(to: first.id)
        sample(40, 1)
        XCTAssertNil(sink.notice)
        XCTAssertEqual(center.events.first?.acknowledged, false)
        sample(45, 0)
        XCTAssertFalse(first.isValid())
        sample(50, 1)
        sample(55, 1)
        let next = try XCTUnwrap(sink.notice)
        try await first.actions[1].run()
        XCTAssertFalse(center.events.contains(where: \.acknowledged))
        try await next.actions[1].run()
        XCTAssertEqual(center.events.filter(\.acknowledged).count, 1)
        XCTAssertEqual(center.events.first?.acknowledged, true)
        XCTAssertFalse(next.isValid())
        sink.setEnabled(.xen, false)
        sample(60, 0)
        sample(65, 1)
        sample(70, 1)
        XCTAssertNil(sink.notice)
    }

    func testServiceAlertsUseOnlyTheNameAndExpireIndependentlyPerTarget() throws {
        let sink = try makeSink()
        defer { sink.setPetVisible(false) }
        let persistence = RunnerPersistence(fileURL: try directory().appending(path: "services.json"))
        let server = RunnerServer(name: "private server", host: "example.invalid", username: "private user")
        let local = RunnerManagedService(identifier: "example", displayName: "Example", kind: .launchd)
        try persistence.save(RunnerLibrary(servers: [server], managedServices: [local]))
        let store = RunnerStore(persistence: persistence)
        let service = RunnerService(identifier: local.identifier, displayName: local.displayName, kind: local.kind,
                                    state: .running, detail: "private log")
        let attempt = store.beginServiceAttempt(service.id)
        store.notifyServiceEnded(service, action: .start, attempt: attempt, failed: false, sink: sink)
        XCTAssertNil(sink.notice)
        sink.setEnabled(.runner, true)
        store.notifyServiceEnded(service, action: .restart, attempt: attempt, failed: false, sink: sink)
        let success = try XCTUnwrap(sink.notice)
        XCTAssertEqual(success.title, "本机服务重启成功")
        XCTAssertEqual(success.detail, "Example")
        XCTAssertEqual(success.actions.map(\.title), ["查看服务", "查看日志"])
        sink.respond(to: success.id)
        let remote = RunnerService(identifier: "example.service", displayName: "Example", kind: .systemd,
                                   state: .failed, detail: "private output")
        let key = "\(server.id):\(remote.id)"
        let other = store.beginServiceAttempt(key)
        store.notifyServiceEnded(remote, on: server, action: .stop, attempt: other, failed: true, sink: sink)
        let failure = try XCTUnwrap(sink.notice)
        XCTAssertEqual(failure.title, "远程服务停止失败")
        XCTAssertEqual(failure.detail, "Example")
        XCTAssertEqual(failure.actions.map(\.title), ["查看结果"])
        XCTAssertTrue(success.isValid())
        _ = store.beginServiceAttempt(service.id)
        XCTAssertFalse(success.isValid())
        XCTAssertTrue(failure.isValid())
        _ = store.beginServiceAttempt(key)
        XCTAssertFalse(failure.isValid())
    }

    func testRunnerRejectsActionsForAnEditedCommandOrDifferentRun() throws {
        let root = try directory()
        let store = RunnerStore(persistence: RunnerPersistence(fileURL: root.appending(path: "tasks.json")))
        let task = RunnerTask(name: "构建", command: "echo original", workingDirectoryPath: root.path,
                              launchMode: .temporary, environment: [])
        store.add(task)
        XCTAssertTrue(store.isCurrentRun(task, startedAt: nil, state: .stopped))
        XCTAssertFalse(store.isCurrentRun(task, startedAt: .now, state: .stopped))
        XCTAssertFalse(store.isCurrentRun(task, startedAt: nil, state: .running))
        var edited = task
        edited.command = "echo replacement"
        store.update(edited)
        XCTAssertFalse(store.isCurrentRun(task, startedAt: nil, state: .stopped))
        XCTAssertTrue(store.isCurrentRun(edited, startedAt: nil, state: .stopped))
    }

    func testTransferCompletionCarriesTheConnectionAndSkipsCancelledItems() async throws {
        let transfers = TransferManager()
        let generation = UUID()
        var results: [FileTransfer] = []
        transfers.onTransferEnded = { results.append($0) }
        transfers.enqueue(direction: .upload, source: "a", destination: "b", totalBytes: 1,
                          connectionGeneration: generation, progressSize: { 0 }) { _ in }
        transfers.enqueue(direction: .download, source: "c", destination: "d", totalBytes: 1,
                          connectionGeneration: generation, progressSize: { 0 }) { _ in throw CocoaError(.fileReadUnknown) }
        transfers.enqueue(direction: .download, source: "e", destination: "f", totalBytes: 1,
                          connectionGeneration: generation, progressSize: { 0 }) { _ in throw CocoaError(.fileReadUnknown) }
        let cancelled = try XCTUnwrap(transfers.transfers.first?.id)
        transfers.cancel(cancelled)
        for _ in 0..<100 where results.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.first { $0.direction == .upload }?.state, .completed)
        XCTAssertEqual(results.first { $0.direction == .download }?.state, .failed)
        XCTAssertTrue(results.allSatisfy { $0.connectionGeneration == generation && $0.id != cancelled })
        XCTAssertEqual(transfers.transfers.first { $0.id == cancelled }?.state, .cancelled)
    }

    func testCodexOnlyEmitsNewCompleteLinesAndNeverReplaysThem() async throws {
        let root = try directory()
        let folder = root.appending(path: "2026/11/18")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        let file = folder.appending(path: "rollout-2026-11-18T09-00-00-\(id).jsonl")
        let reader = PetCodexEvents(root: root, since: try Date("2026-11-18T09:00:00Z", strategy: .iso8601))
        let rows = """
        {"type":"session_meta","payload":{"id":"\(id)","source":"cli"}}
        {"type":"event_msg","timestamp":"2026-11-18T08:59:59Z","payload":{"type":"task_complete"}}
        {"type":"response_item","timestamp":"2026-11-18T09:00:01Z","payload":{"type":"task_complete"}}
        {"type":"event_msg","timestamp":"2026-11-18T09:00:02Z","payload":{"type":"user_message","message":"task_complete"}}
        {"type":"event_msg","timestamp":"2026-11-18T09:00:03.024Z","payload":{"type":"task_complete","last_agent_message":"private"}}
        """
        try Data(rows.utf8).write(to: file)
        var results = await reader.completed(in: file)
        XCTAssertTrue(results.isEmpty, "A partial line may still be in the middle of a write")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([10]))
        try handle.close()
        results = await reader.completed(in: file)
        XCTAssertEqual(results, [id])
        results = await reader.completed(in: file)
        XCTAssertTrue(results.isEmpty)
        try Data((rows + "\n").utf8).write(to: file, options: .atomic)
        results = await reader.completed(in: file)
        XCTAssertTrue(results.isEmpty, "Replacing a file with the same events must not duplicate them")
    }

    func testCodexRejectsUnrelatedFilesSymlinksAndSubagents() async throws {
        let root = try directory()
        let folder = root.appending(path: "2026/11/18")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        let file = folder.appending(path: "rollout-2026-11-18T09-00-00-\(id).jsonl")
        let other = root.appending(path: file.lastPathComponent)
        let reader = PetCodexEvents(root: root, since: .distantPast)
        let data = """
        {"type":"session_meta","payload":{"id":"\(id)","source":"cli"}}
        {"type":"event_msg","timestamp":"2026-11-18T09:00:03Z","payload":{"type":"task_complete"}}

        """
        try data.write(to: other, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        for candidate in [file, other] {
            let result = await reader.completed(in: candidate)
            XCTAssertTrue(result.isEmpty)
        }
        try FileManager.default.removeItem(at: file)
        try data.replacingOccurrences(of: "cli", with: "subagent").write(to: file, atomically: true, encoding: .utf8)
        let result = await reader.completed(in: file)
        XCTAssertTrue(result.isEmpty)
    }
}
