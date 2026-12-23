import Foundation
import Testing
@testable import inchspace

@MainActor
struct FileSyncTests {
    @Test func executionResultIsIndependentOfTheSchedule() {
        var task = FileSyncTask(serverID: UUID())
        #expect(task.resultState(running: false, awaitingTrust: false) == .waiting)
        task.lastSuccess = .now
        #expect(task.resultState(running: false, awaitingTrust: false) == .succeeded)
        task.log = "同步失败：没有读取权限"
        task.enabled = false
        #expect(task.planLabel.contains("已暂停"))
        #expect(task.resultState(running: false, awaitingTrust: false) == .failed)
        #expect(task.resultState(running: false, awaitingTrust: true) == .reviewing)
        #expect(task.resultState(running: true, awaitingTrust: false) == .running)
        task.log = "同步已取消，下次将继续增量同步。"
        #expect(task.resultState(running: false, awaitingTrust: false) == .cancelled)
    }

    @Test func dryRunCountsUnicodeNamesAndDeletesWithoutWritingOrApplyingExclusions() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source")
        let destination = root.appending(path: "destination")
        for dir in [source, destination] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("new".utf8).write(to: source.appending(path: "中文 | sample"))
        try Data("excluded".utf8).write(to: source.appending(path: "debug.log"))
        try Data("updated".utf8).write(to: source.appending(path: "edit"))
        try Data("old".utf8).write(to: destination.appending(path: "edit"))
        try Data("keep".utf8).write(to: destination.appending(path: "delete"))
        let task = FileSyncTask(serverID: UUID(), remotePath: source.path + "/", excludes: "*.log", deletesLocalFiles: true)
        let args = FileSyncTask.arguments(task, destination: destination.path, ssh: [], preview: true)
        #expect(args.contains("--dry-run"))
        #expect(!FileSyncTask.arguments(task, destination: destination.path, ssh: []).contains("--dry-run"))
        let result = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: args)
        #expect(result.status == 0, "\(result.output)")
        let preview = try await FileSyncPreview.parse(result.output)
        #expect(preview.counts[.add] == 1 && preview.counts[.replace] == 1 && preview.counts[.delete] == 1)
        #expect(preview.totalBytes == 10)
        #expect(preview.changes.first { $0.kind == .add }?.path == "中文 | sample")
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted() == ["delete", "edit"])
        #expect(try String(contentsOf: destination.appending(path: "edit"), encoding: .utf8) == "old")
        #expect(try String(contentsOf: destination.appending(path: "delete"), encoding: .utf8) == "keep")
    }

    @Test func dryRunPrioritizesDeletesAndOverwritesAndSearchesEveryPage() async throws {
        let count = 512
        let rows = (0..<count).map { "INCH|>f+++++++++|10|item \($0)" }.joined(separator: "\n")
        let result = try await FileSyncPreview.parse(rows + "\nINCH|cd+++++++++|128|new/\nINCH|*deleting  |0|old\n*deleting other\nINCH|>f.s.....|20|EDIT\n")
        #expect(result.counts[.delete] == 2)
        #expect(result.counts[.add] == count + 1)
        #expect(result.count == count + 4)
        #expect(result.totalBytes == Int64(count * 10 + 20))
        #expect(result.changes.count == result.count)
        #expect(result.changes.prefix(3).map(\.kind) == [.delete, .delete, .replace])
        #expect(result.page(0, matching: "", kind: nil).pages == 6)
        #expect(result.page(8, matching: "", kind: nil).rows.count == 16)
        #expect(result.page(0, matching: "edit", kind: .replace).rows.first?.path == "EDIT")
        #expect(result.page(0, matching: "item 511", kind: .add).count == 1)
        await #expect(throws: (any Error).self) { try await FileSyncPreview.parse("INCH|>f+++++++++|-1|broken") }
        await #expect(throws: (any Error).self) { try await FileSyncPreview.parse("*deleting") }
        await #expect(throws: (any Error).self) { try await FileSyncPreview.parse("*deleting ") }
    }

    @Test func dryRunTreatsTypeChangesAsOverwritesEvenWithoutDeletionEnabled() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source")
        let destination = root.appending(path: "destination")
        let fm = FileManager.default
        try fm.createDirectory(at: source.appending(path: "原文件"), withIntermediateDirectories: true)
        try fm.createDirectory(at: destination.appending(path: "原目录"), withIntermediateDirectories: true)
        try Data("server".utf8).write(to: source.appending(path: "原目录"))
        try Data("child".utf8).write(to: source.appending(path: "原文件/child"))
        try Data("local".utf8).write(to: destination.appending(path: "原文件"))
        let task = FileSyncTask(serverID: UUID(), remotePath: source.path + "/")
        let args = FileSyncTask.arguments(task, destination: destination.path, ssh: [], preview: true)
        let result = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: args)
        #expect(result.status == 0, "\(result.output)")
        let report = try await FileSyncPreview.parse(result.output, destination: destination)
        #expect(Set(report.changes.filter { $0.kind == .replace }.map(\.path)) == ["原目录", "原文件/"])
        #expect(report.changes.last?.kind == .add && report.changes.last?.path == "原文件/child")
        #expect(try Data(contentsOf: destination.appending(path: "原文件")) == Data("local".utf8))
        #expect(try fm.contentsOfDirectory(atPath: destination.appending(path: "原目录").path).isEmpty)

        try Data().write(to: destination.appending(path: "line\nbreak"))
        let escaped = try await FileSyncPreview.parse("INCH|cd+++++++|0|line\\#012break/", destination: destination)
        #expect(escaped.counts[.replace] == 1)
        for invalid in ["../outside", "\\#056\\#056/outside", "/absolute"] {
            await #expect(throws: (any Error).self) {
                try await FileSyncPreview.parse("INCH|>f+++++++|0|" + invalid, destination: destination)
            }
        }
    }

    @Test func previewUsesIsolatedTrustAndNeverStartsARealTransfer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let server = Server(name: "演示", host: "fixture.invalid", user: "demo", credentialID: UUID())
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary(servers: [server]))
        let manager = ServerManager(persistence: persistence, credentialStore: SSHCredentialStore(
            storedPassword: { _ in nil }, savePassword: { _, _ in }, deletePassword: { _ in }))
        let transport = ManualSyncTransport()
        let file = root.appending(path: "sync.json")
        let store = FileSyncStore(fileURL: file) { _ in transport }
        var task = FileSyncTask(name: "同步", serverID: server.id, remotePath: "/test data", localPath: folder.path,
                                localBookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: folder),
                                deletesLocalFiles: true, enabled: false)
        #expect(store.save(task))
        store.start(manager: manager)
        let request = FileSyncPreviewRequest(task: task, server: server, saved: task)
        let initial = try Data(contentsOf: file)
        let trust = PendingHostTrust(host: server.host, algorithm: "test", fingerprint: "test", keyLine: "test", changed: false)
        transport.onConnect = { throw RemoteFileError.hostNotTrusted(trust) }
        await #expect(throws: (any Error).self) { try await store.preview(request) }
        #expect(store.pendingTrust == nil)
        transport.onConnect = nil
        let report = try await store.preview(request, accepting: trust)
        #expect(transport.accepted == [trust.id])
        #expect(report.count == 1)
        #expect(transport.previews == [task.source(for: server)])
        #expect(transport.transfers.isEmpty && store.running.isEmpty && store.transferIDs.isEmpty)
        #expect(try Data(contentsOf: file) == initial)
        #expect(store.tasks == [task])
        task.excludes = "*.txt"
        #expect(store.save(task))
        #expect(!store.isCurrent(request))
        await #expect(throws: (any Error).self) { try await store.preview(request) }
        #expect(transport.connections == 2)
        #expect(transport.transfers.isEmpty)
    }

    @Test func previewDistinguishesZeroLengthFilesFromChangesWithoutSizes() async throws {
        let unsized = try await FileSyncPreview.parse("*deleting old\nINCH|cd+++++++++|128|new/")
        let emptyFile = try await FileSyncPreview.parse("INCH|>f+++++++++|0|new/empty")
        #expect(unsized.totalBytes == 0 && !unsized.hasSourceSizes)
        #expect(emptyFile.totalBytes == 0 && emptyFile.hasSourceSizes)
    }

    @Test func previewChecksTheExactPathAndConnectionBytesEvenForDrafts() {
        let server = Server(name: "预览", host: "preview.invalid", user: "é", credentialID: UUID())
        let saved = FileSyncTask(name: "任务", serverID: server.id, remotePath: "/é", localPath: "/é", excludes: "*.é")
        var draft = saved
        draft.remotePath = "/draft"
        let request = FileSyncPreviewRequest(task: draft, server: server, saved: saved)
        #expect(request.matches(saved, servers: [server]))
        #expect(!request.matches(draft, servers: [server]))
        for field in [\FileSyncTask.remotePath, \.localPath, \.excludes] {
            var changed = saved
            changed[keyPath: field] = saved[keyPath: field].decomposedStringWithCanonicalMapping
            #expect(changed == saved)
            #expect(!request.matches(changed, servers: [server]))
        }
        var changedServer = server
        changedServer.user = "e\u{301}"
        #expect(!request.matches(saved, servers: [changedServer]))
        let unsaved = FileSyncPreviewRequest(task: draft, server: server, saved: nil)
        #expect(unsaved.matches(nil, servers: [server]))
        #expect(!unsaved.matches(saved, servers: [server]))
    }

    @Test func reviewRetiresSynchronouslyEvenIfTheSameRequestBecomesCurrentAgain() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let server = Server(name: "演示", host: "fixture.invalid", user: "demo", credentialID: UUID())
        let credential = SSHCredential(id: server.credentialID, serverID: server.id, authentication: .agent)
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary(servers: [server], credentials: [credential]))
        let manager = ServerManager(persistence: persistence, credentialStore: SSHCredentialStore(
            storedPassword: { _ in nil }, savePassword: { _, _ in }, deletePassword: { _ in }))
        let transport = ManualSyncTransport()
        let store = FileSyncStore(fileURL: root.appending(path: "sync.json")) { _ in transport }
        let task = FileSyncTask(name: "预览", serverID: server.id, remotePath: "/test", localPath: folder.path,
                                localBookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: folder), enabled: false)
        try #require(store.save(task))
        store.start(manager: manager)
        let request = FileSyncPreviewRequest(task: task, server: server, saved: task)
        var other = task
        other.id = UUID()
        other.localPath = root.appending(path: "other").path
        let report = try await FileSyncPreview.parse("*deleting stale/item")
        for action in ["task", "server", "quit", "remove"] {
            let model = FileSyncPreviewReviewModel(requestID: request.id, isCurrent: {
                store.isReady(for: manager) && store.isCurrent(request)
            }, load: { _ in report })
            let observation = store.observePreview(request, for: manager) { model.invalidate() }
            defer { observation.cancel() }
            await model.start()?.value
            let ready = model.attempt
            await model.openReview(ready)?.value
            let reviewing = model.attempt
            #expect(store.save(other))
            #expect(store.save(task))
            #expect(model.review?.changeCount == 1)
            switch action {
            case "task":
                var changed = task
                changed.excludes = "*.log"
                #expect(store.save(changed))
                #expect(store.save(task))
            case "server":
                var changed = server
                changed.port += 1
                try manager.saveServer(changed, credential: credential, password: nil, adding: false)
                try manager.saveServer(server, credential: credential, password: nil, adding: false)
            case "quit":
                store.beginTerminationCheck()
                store.cancelTerminationCheck()
            default:
                #expect(store.delete(task))
                #expect(store.save(task))
            }
            #expect(store.isCurrent(request) && store.isReady(for: manager))
            #expect(model.invalidated && model.review == nil && model.preview == nil)
            model.endReview(reviewing)
            #expect(!model.consumeRun(ready))
            #expect(model.restart(model.attempt) == nil)
        }
        #expect(transport.connections == 0 && transport.transfers.isEmpty)
        #expect(await store.prepareForTermination())
    }

    @Test func dismissingLoadErrorCannotOverwriteUnreadableTasks() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "tasks.json")
        let damaged = Data("[{incomplete".utf8)
        try damaged.write(to: file)
        let store = FileSyncStore(fileURL: file)
        let task = FileSyncTask(name: "备份", serverID: UUID(), remotePath: "/source", localPath: root.path,
                                localBookmark: Data([1]), enabled: false)
        #expect(store.errorMessage != nil)
        store.errorMessage = nil
        #expect(!store.save(task))
        #expect(store.errorMessage != nil)
        store.errorMessage = nil
        #expect(!store.delete(task))
        #expect(store.errorMessage != nil)
        #expect(store.tasks.isEmpty)
        #expect(try Data(contentsOf: file) == damaged)
    }

    @Test func protectedTransfersStopBeforeUnsafeWritesAndWatchErrorsClearOnPause() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appending(path: "test")
        try Data("old".utf8).write(to: output)
        let server = Server(name: "演示", host: "fixture.invalid", user: "demo", credentialID: UUID())
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary(servers: [server]))
        let manager = ServerManager(persistence: persistence, credentialStore: SSHCredentialStore(
            storedPassword: { _ in nil }, savePassword: { _, _ in }, deletePassword: { _ in }))
        let transport = ManualSyncTransport()
        let store = FileSyncStore(fileURL: root.appending(path: "sync.json")) { _ in transport }
        var task = FileSyncTask(name: "同步", serverID: server.id, remotePath: "/test", localPath: folder.path,
                                localBookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: folder),
                                enabled: false, historyPolicy: FileSyncHistoryPolicy())
        #expect(store.save(task))
        store.start(manager: manager)
        transport.onTransfer = { try Data("changed".utf8).write(to: output) }
        try await store.perform(.sync, id: task.id)
        #expect(try await store.history.list().first?.entries.first?.path == "test")
        #expect(store.tasks.first?.lastDuration != nil && store.tasks.first?.lastChangeCount == 0)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "unsafe"), withDestinationURL: output)
        await #expect(throws: (any Error).self) { try await store.perform(.sync, id: task.id) }
        #expect(transport.transfers.count == 1)
        task.enabled = true; task.mode = .realtime
        #expect(store.save(task))
        for _ in 0..<50 where !store.isWatchUnavailable(task.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.isWatchUnavailable(task.id))
        #expect(store.watchFailuresForReview.isEmpty)
        try await store.perform(.pause, id: task.id)
        #expect(!store.isWatchUnavailable(task.id))
        #expect(try await store.history.list().count == 1)
    }

    @Test func privatePermissionsApplyToBothNewAndReplacedSyncFiles() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "tasks.json")
        let store = FileSyncStore(fileURL: file)
        let task = FileSyncTask(name: "备份", serverID: UUID(), remotePath: "/source", localPath: root.path,
                                localBookmark: Data([1]), enabled: false)
        #expect(store.save(task))
        #expect(try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int == 0o700)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(store.delete(task))
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test(arguments: [false, true]) func pullChecksServerAndDirectoryBeforeWritingEvenWithDeletionEnabled(automatic: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appending(path: "local", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var server = Server(name: "测试", host: "source.invalid", user: "test", credentialID: UUID())
        let credential = SSHCredential(id: server.credentialID, serverID: server.id, authentication: .agent)
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary(servers: [server], credentials: [credential]))
        let manager = ServerManager(persistence: persistence, credentialStore: SSHCredentialStore(
            storedPassword: { _ in nil }, savePassword: { _, _ in }, deletePassword: { _ in }))
        let transport = ManualSyncTransport()
        let store = FileSyncStore(fileURL: root.appending(path: "sync.json")) { _ in transport }
        let task = FileSyncTask(name: "备份", serverID: server.id, remotePath: "/source", localPath: destination.path,
                                localBookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: destination),
                                deletesLocalFiles: true, enabled: false)
        #expect(store.save(task))
        store.start(manager: manager)
        func pull() async throws {
            let transfer = try #require(store.run(task.id, automatic: automatic))
            try await transfer.value
        }
        try await pull()
        #expect(transport.transfers == [task.id])
        #expect(store.tasks.first?.approvedTarget == nil)

        server.port += 1
        let changed = server
        transport.onConnect = { manager.update(changed, credential: credential, password: nil) }
        await #expect(throws: (any Error).self) { try await pull() }
        #expect(manager.servers.first?.port == changed.port)
        #expect(store.tasks.first?.lastFailure != nil)
        #expect(transport.transfers == [task.id])

        transport.onConnect = {
            try FileManager.default.moveItem(at: destination, to: root.appending(path: "original"))
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        }
        await #expect(throws: (any Error).self) { try await pull() }
        #expect(transport.connections == 3)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "original").path))
        #expect(store.tasks.first?.lastFailure != nil)
        #expect(transport.transfers == [task.id])
    }

    @Test func duplicatePreservesRemoteConfigurationAndRequiresDistinctLocalFolder() {
        let task = FileSyncTask(name: "备份", serverID: UUID(), remotePath: "/srv/source", localPath: "/tmp/source", localBookmark: Data([1]), excludes: "*.tmp", lastSuccess: Date(), log: "同步失败：示例")
        let copy = task.duplicateDraft
        #expect(copy.id != task.id && copy.name == "备份 副本")
        #expect(copy.serverID == task.serverID && copy.remotePath == task.remotePath && copy.excludes == "*.tmp")
        #expect(copy.localPath.isEmpty && copy.localBookmark == nil && copy.lastSuccess == nil)
        #expect(copy.validationError != nil && task.lastFailure == "示例" && copy.lastFailure == nil)
    }

    @Test func batchPauseEnableAndDeletePersistAcrossReloads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("tasks.json")
        let store = FileSyncStore(fileURL: file)
        let tasks = ["a", "b"].map { FileSyncTask(name: $0, serverID: UUID(), remotePath: "/fixture", localPath: root.appendingPathComponent($0).path, localBookmark: Data([1]), enabled: false) }
        for task in tasks { #expect(store.save(task)); try await store.perform(.enable, id: task.id) }
        let enabled = FileSyncStore(fileURL: file).tasks.map(\.enabled)
        #expect(enabled == [true, true])
        for task in tasks { try await store.perform(.pause, id: task.id) }
        #expect(FileSyncStore(fileURL: file).tasks.allSatisfy { !$0.enabled })
        for task in tasks { try await store.perform(.delete, id: task.id) }
        #expect(FileSyncStore(fileURL: file).tasks.isEmpty)
    }

    @Test func oldTaskConfigurationsRemainScheduled() throws {
        let old = FileSyncTask(name: "旧任务", serverID: UUID())
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        object.removeValue(forKey: "realtime")
        var decoded = try JSONDecoder().decode(FileSyncTask.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.mode == .scheduled)
        decoded.mode = .realtime
        #expect(decoded.realtime?.executable == "/usr/local/bin/inchspace-sync-watch")
        let restored = try JSONDecoder().decode(FileSyncTask.self, from: JSONEncoder().encode(decoded))
        #expect(restored.mode == .realtime)
        decoded.mode = .scheduled
        #expect(decoded.realtime == nil)
    }

    @Test func watchProtocolValidatesErrorsAndVersion() throws {
        #expect(try FileSyncWatchEvent.parse(Data(#"{"protocol":1,"type":"ready"}"#.utf8)).type == "ready")
        #expect(throws: (any Error).self) { try FileSyncWatchEvent.parse(Data(#"{"protocol":2,"type":"ready"}"#.utf8)) }
        #expect(throws: (any Error).self) { try FileSyncWatchEvent.parse(Data(#"{"protocol":1,"type":"error","message":"permission denied"}"#.utf8)) }
        #expect(throws: (any Error).self) { try FileSyncWatchEvent.parse(Data("sh: missing watcher".utf8)) }
    }

    @Test func eventStreamDeliversEventsAndStopsRemoteInput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("watch.sh")
        let stopped = root.appendingPathComponent("stopped")
        let body = "printf '%s\\n' '{\"protocol\":1,\"type\":\"ready\"}' '{\"protocol\":1,\"type\":\"change\"}'\ncat >/dev/null\nprintf done > " + FileSyncTask.shellQuote(stopped.path)
        try Data(body.utf8).write(to: script)
        let session = FileSyncWatchSession()
        var received: [String] = []
        do {
            for try await event in session.events(executable: "/bin/sh", arguments: [script.path]) {
                received.append(event.type)
                if received.count == 2 { session.stop() }
            }
        } catch { /* A stopped stream terminates with cancellation. */ }
        #expect(received == ["ready", "change"])
    }

    @Test func canceledStreamDoesNotLaunchProcess() async {
        let session = FileSyncWatchSession()
        session.stop()
        do {
            for try await _ in session.events(executable: "/bin/sh", arguments: ["-c", "exit 0"]) {
                Issue.record("Canceled stream should not yield events")
            }
        } catch { #expect(error is CancellationError) }
    }

    @Test func canceledTransferDoesNotLaunchProcess() async {
        let cancellation = CancellableProcess()
        cancellation.cancel()
        do {
            _ = try await OpenSSHProcess.run(executable: "/bin/sh", arguments: ["-c", "exit 0"], cancellation: cancellation)
            Issue.record("Canceled transfer should not launch a process")
        } catch { #expect(error is CancellationError) }
    }

    private func terminationFixture(at root: URL, realtime: Bool) throws -> (FileSyncStore, ServerManager, FileSyncTask, ManualSyncTransport) {
        let folder = root.appending(path: "local", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let server = Server(name: "演示", host: "fixture.invalid", user: "demo", credentialID: UUID())
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary(servers: [server]))
        let manager = ServerManager(persistence: persistence, credentialStore: SSHCredentialStore(
            storedPassword: { _ in nil }, savePassword: { _, _ in }, deletePassword: { _ in }))
        let transport = ManualSyncTransport()
        let store = FileSyncStore(fileURL: root.appending(path: "sync.json")) { _ in transport }
        var task = FileSyncTask(name: "退出检查", serverID: server.id, remotePath: "/source", localPath: folder.path,
                                localBookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: folder))
        if realtime {
            task.mode = .realtime
            task.lastAttempt = .now // Only the watch signal can schedule a pull during this test.
        }
        try #require(store.save(task))
        return (store, manager, task, transport)
    }

    private func waitForSyncState(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(predicate())
    }

    @Test(arguments: [false, true]) func cancellingQuitResumesDueTimersAndDeferredWatchChangesExactlyOnce(realtime: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, manager, task, transport) = try terminationFixture(at: root, realtime: realtime)
        let events = AsyncThrowingStream<FileSyncWatchEvent, Error>.makeStream()
        transport.watchStream = events.stream
        if realtime { store.start(manager: manager) }
        store.beginTerminationCheck()
        if realtime {
            events.continuation.yield(FileSyncWatchEvent(protocol: 1, type: "ready", message: nil))
            try await waitForSyncState { store.watchStatus[task.id]?.contains("实时监听中") == true }
        } else {
            store.start(manager: manager)
        }
        #expect(store.running.isEmpty && transport.transfers.isEmpty)
        #expect(store.run(task.id) == nil)
        store.cancelTerminationCheck()
        store.cancelTerminationCheck()
        #expect(store.running == [task.id])
        try await waitForSyncState { store.running.isEmpty }
        #expect(transport.transfers == [task.id])
        #expect(await store.prepareForTermination())
    }

    @Test func confirmedQuitCancelsTransferAndWatchWithoutLaunchingQueuedFollowup() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, manager, task, transport) = try terminationFixture(at: root, realtime: true)
        let events = AsyncThrowingStream<FileSyncWatchEvent, Error>.makeStream()
        transport.watchStream = events.stream
        transport.onTransfer = { try await Task.sleep(for: .seconds(30)) }
        store.start(manager: manager)
        let worker = try #require(store.run(task.id))
        try await waitForSyncState { transport.transfers.count == 1 }
        events.continuation.yield(FileSyncWatchEvent(protocol: 1, type: "ready", message: nil))
        try await waitForSyncState { store.watchStatus[task.id]?.contains("实时监听中") == true }
        store.beginTerminationCheck()
        #expect(!worker.isCancelled)
        #expect(await store.prepareForTermination())
        #expect(worker.isCancelled)
        let cancellation = try #require(transport.lastCancellation)
        #expect(throws: CancellationError.self) { try cancellation.checkCancellation() }
        #expect(store.running.isEmpty && store.transferIDs.isEmpty && store.watchStatus.isEmpty)
        #expect(transport.disconnects == 2)
        #expect(store.tasks.first?.resultState(running: false, awaitingTrust: false) == .cancelled)
        store.cancelTerminationCheck()
        store.start(manager: manager)
        #expect(!store.isReady(for: manager))
        #expect(!store.save(task) && !store.delete(task))
        #expect(store.run(task.id) == nil)
        #expect(transport.transfers == [task.id])
    }

    @Test func quitTimesOutOnUnresponsiveTransferAndLateCompletionCannotRestartSync() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, manager, task, transport) = try terminationFixture(at: root, realtime: false)
        var release: CheckedContinuation<Void, Never>?
        transport.onTransfer = { await withCheckedContinuation { release = $0 } }
        store.start(manager: manager)
        try await waitForSyncState { release != nil }
        store.beginTerminationCheck()
        #expect(await !store.prepareForTermination(timeout: .milliseconds(30)))
        #expect(store.running == [task.id])
        release?.resume()
        #expect(await store.prepareForTermination())
        #expect(store.tasks.first?.lastSuccess == nil)
        #expect(store.running.isEmpty && transport.transfers == [task.id])
    }

    @Test func shellQuotingPreservesSpecialCharacters() async throws {
        let value = "/files with spaces/a'b;$HOME`id`/"
        let result = try await OpenSSHProcess.run(executable: "/bin/sh", arguments: ["-c", "printf '%s' " + FileSyncTask.shellQuote(value)])
        #expect(result.status == 0)
        #expect(result.output == value)
    }

    @Test func deletionRequiresExplicitSettingAndExcludesAreArguments() {
        var task = FileSyncTask(serverID: UUID(), remotePath: "user@host:'/data/'", excludes: "*.log\n.git/\n--delete")
        let args = FileSyncTask.arguments(task, destination: "/tmp/My Files", ssh: ["/usr/bin/ssh"])
        #expect(!args.contains("--delete-after"))
        #expect(args.suffix(3) == ["--", task.remotePath, "/tmp/My Files/"])
        #expect(args.contains("--exclude"))
        task.deletesLocalFiles = true
        #expect(FileSyncTask.arguments(task, destination: "/tmp/My Files", ssh: []).contains("--delete-after"))
    }

    @Test func overlappingDirectoriesAreRejected() {
        #expect(FileSyncStore.overlaps("/tmp/sync", "/tmp/sync/sub"))
        #expect(FileSyncStore.overlaps("/tmp/sync/sub", "/tmp/sync"))
        #expect(FileSyncStore.overlaps("/tmp/sync/../sync", "/tmp/sync"))
        #expect(!FileSyncStore.overlaps("/tmp/sync", "/tmp/sync-other"))
    }

    @Test func configurationSurvivesRestartAndRejectsOverlap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("tasks.json")
        let store = FileSyncStore(fileURL: file)
        var task = FileSyncTask(name: "备份", serverID: UUID(), remotePath: "/data", localPath: destination.path,
                                localBookmark: Data("bookmark-fixture".utf8))
        #expect(store.save(task))
        #expect(FileSyncStore(fileURL: file).tasks.first?.id == task.id)
        task.id = UUID()
        #expect(!store.save(task))
        store.delete(store.tasks[0])
        #expect(FileSyncStore(fileURL: file).tasks.isEmpty)
        #expect(FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func rsyncCopiesUpdatesExcludesAndDeletesOnlyWhenEnabled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("remote files 'quoted'")
        let destination = root.appendingPathComponent("local files")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = root.appendingPathComponent("test-ssh")
        try Data("#!/bin/sh\nshift\nexec /bin/sh -c \"$*\"\n".utf8).write(to: ssh)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
        let input = source.appendingPathComponent("hello.txt")
        try Data("first".utf8).write(to: input)
        try Data("excluded".utf8).write(to: source.appendingPathComponent("debug.log"))
        var task = FileSyncTask(serverID: UUID(), remotePath: "fixture:" + FileSyncTask.shellQuote(source.path + "/"), excludes: "*.log")
        let first = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: [ssh.path]))
        #expect(first.status == 0, "\(first.output)")
        #expect(try String(contentsOf: destination.appendingPathComponent("hello.txt"), encoding: .utf8) == "first")
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("debug.log").path))
        try Data("updated file".utf8).write(to: input)
        let updated = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: [ssh.path]))
        #expect(updated.status == 0)
        #expect(try String(contentsOf: destination.appendingPathComponent("hello.txt"), encoding: .utf8) == "updated file")
        try FileManager.default.removeItem(at: input)
        let preserved = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: [ssh.path]))
        #expect(preserved.status == 0)
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("hello.txt").path))
        task.deletesLocalFiles = true
        let deleted = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: [ssh.path]))
        #expect(deleted.status == 0, "\(deleted.output)")
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("hello.txt").path))
    }

    @Test func realtimeChecksumDetectsSameSizeSameTimestampRewrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = source.appendingPathComponent("same.txt")
        let output = destination.appendingPathComponent("same.txt")
        try Data("AAAA".utf8).write(to: input)
        try Data("BBBB".utf8).write(to: output)
        let date = Date(timeIntervalSince1970: 1700000000)
        for file in [input, output] { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path) }
        var task = FileSyncTask(serverID: UUID(), remotePath: source.path + "/")
        task.mode = .realtime
        let result = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: []))
        #expect(result.status == 0, "\(result.output)")
        #expect(try String(contentsOf: output, encoding: .utf8) == "AAAA")
    }

    @Test func installerCommandPreservesPathsAndCleansStaging() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = root.appendingPathComponent("arguments")
        let body = "#!/bin/sh\nprintf '%s\\n' \"$@\" > " + FileSyncTask.shellQuote(record.path)
        try Data(body.utf8).write(to: source.appendingPathComponent("install.sh"))
        try Data("fixture".utf8).write(to: source.appendingPathComponent("SHA256SUMS"))
        for (name, script) in [("id", "#!/bin/sh\necho 0\n"), ("sha256sum", "#!/bin/sh\nexit 0\n")] {
            let url = bin.appendingPathComponent(name)
            try Data(script.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        let archive = root.appendingPathComponent("archive 'quoted'.tar.gz")
        let packed = try await OpenSSHProcess.run(executable: "/usr/bin/tar", arguments: ["-czf", archive.path, "-C", source.path, "install.sh", "SHA256SUMS"])
        #expect(packed.status == 0)
        let directory = "/data/a'b; $(printf nope) % directory"
        let command = RemoteFileService.watcherInstallCommand(archivePath: archive.path, remoteDirectory: directory, user: "capture")
        let result = try await OpenSSHProcess.run(executable: "/bin/sh", arguments: ["-c", command], environment: ["PATH": bin.path + ":/usr/bin:/bin"])
        #expect(result.status == 0, "\(result.output)")
        #expect(try String(contentsOf: record, encoding: .utf8) == "--path\n" + directory + "\n--user\ncapture\n")
        #expect(!FileManager.default.fileExists(atPath: archive.path))
    }

    @Test func invalidRemotePathsAndIntervalsAreRejected() {
        var task = FileSyncTask(name: "备份", serverID: UUID(), remotePath: "relative", localPath: "/tmp/sync", localBookmark: Data())
        #expect(task.validationError != nil)
        task.remotePath = "/data\ninvalid"
        #expect(task.validationError != nil)
        task.remotePath = "/data"
        task.interval = 0
        #expect(task.validationError != nil)
        task.interval = 60
        #expect(task.validationError == nil)
    }
}

@MainActor
private final class ManualSyncTransport: FileSyncTransport {
    var onConnect: (() throws -> Void)?
    var onTransfer: (() async throws -> Void)?
    var watchStream: AsyncThrowingStream<FileSyncWatchEvent, Error>?
    var lastCancellation: CancellableProcess?
    var disconnects = 0
    var connections = 0
    var transfers: [UUID] = []
    var previews: [FileSyncTask] = []
    var accepted: [UUID] = []

    func connect(server: Server, credential: SSHCredential?) async throws -> String {
        connections += 1
        try onConnect?()
        return "/"
    }

    func synchronize(_ task: FileSyncTask, to destination: URL, cancellation: CancellableProcess) async throws -> String {
        transfers.append(task.id)
        lastCancellation = cancellation
        try await onTransfer?()
        return ""
    }

    func previewChanges(_ task: FileSyncTask, to destination: URL) async throws -> FileSyncPreview {
        previews.append(task)
        return try await FileSyncPreview.parse("*deleting old")
    }
    func trust(_ request: PendingHostTrust) throws { accepted.append(request.id) }
    func watch(_ task: FileSyncTask, session: FileSyncWatchSession) throws -> AsyncThrowingStream<FileSyncWatchEvent, Error> {
        if let watchStream { return watchStream }
        throw CancellationError()
    }
    func disconnect() { disconnects += 1 }
}
