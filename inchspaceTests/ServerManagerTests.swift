import XCTest
@testable import inchspace

@MainActor
final class ServerManagerTests: XCTestCase {
    func testDeleteRetryReloadsFailedServerAndRequiresFreshReview() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        let failed = Server(name: "失败", host: "one.invalid", user: "demo", credentialID: UUID())
        let other = Server(name: "成功", host: "two.invalid", user: "demo", credentialID: UUID())
        try persistence.save(ServerLibrary(servers: [failed, other]))
        var attempts = 0
        let store = SSHCredentialStore(storedPassword: { id in
            if id == failed.id {
                attempts += 1
                if attempts == 1 { throw CocoaError(.fileWriteNoPermission) }
            }
            return nil
        }, savePassword: { _, _ in XCTFail() }, deletePassword: { _ in XCTFail() })
        let manager = ServerManager(persistence: persistence, credentialStore: store)
        let batch = AppBatchOperation<String>()
        var review: ServerImpactReview?
        ServerImpactReview.delete(manager.servers, manager: manager, batch: batch, review: { review = $0 }, completed: { _ in })
        for _ in 0..<100 where batch.running { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(batch.canRetry)
        XCTAssertEqual(manager.servers.map(\.id), [failed.id])
        var changed = failed
        changed.name = "新名称"
        manager.update(changed, credential: .init(id: changed.credentialID, serverID: changed.id, authentication: .agent), password: nil)
        let dependent = Server(name: "关联", host: "child.invalid", user: "test", credentialID: UUID(), jumpHostID: failed.id)
        manager.add(dependent, credential: .init(id: dependent.credentialID, serverID: dependent.id, authentication: .agent), password: nil)
        batch.retry()
        let next = try XCTUnwrap(review)
        XCTAssertEqual(next.targets.map(\.name), [changed.name])
        let impact = ServerDependencies().impact(of: next.targets, in: manager.servers)
        XCTAssertEqual(impact.items.map(\.id), [.server(dependent.id)])
        XCTAssertFalse(batch.running)
        XCTAssertEqual(manager.servers.count, 2)
    }

    func testConnectionChangeReportsTasksAndJumpDependentsWithoutModifyingEither() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let gateway = Server(name: "网关", host: "gateway.invalid", user: "test", credentialID: UUID())
        let child = Server(name: "内部主机", host: "child.invalid", user: "test", credentialID: UUID(), jumpHostID: gateway.id)
        let sync = FileSyncStore(fileURL: root.appending(path: "sync.json"))
        let task = FileSyncTask(name: "资料", serverID: gateway.id, remotePath: "/fixture", localPath: root.path, localBookmark: Data([1]))
        XCTAssertTrue(sync.save(task))
        let dependencies = ServerDependencies(sync: sync)
        let impact = dependencies.impact(of: [gateway], in: [gateway, child])
        XCTAssertEqual(impact.items.map(\.name), [task.name, child.name])
        XCTAssertEqual(impact.items.map(\.id), [.sync(task.id), .server(child.id)])
        XCTAssertEqual(impact.enabledCount, 1)
        XCTAssertTrue(impact.warning(deleting: true).contains("不会自动改绑"))
        XCTAssertTrue(impact.warning(deleting: false).contains("新地址"))
        XCTAssertEqual(dependencies.impact(of: [gateway, child], in: [gateway, child]).items.map(\.id), [.sync(task.id)])
        XCTAssertTrue(dependencies.impact(of: [child], in: [gateway, child]).isEmpty)
        XCTAssertEqual(sync.tasks, [task])
    }

    func testImpactSearchKeepsEveryObjectAndOnlyRequestsReadOnlyRoutes() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let gateway = Server(name: "跳板", host: "gateway.invalid", user: "test", credentialID: UUID())
        let servers = (1...6).map { index in
            Server(name: "同名站点", host: "host-\(index).invalid", user: "test", credentialID: UUID(), jumpHostID: gateway.id)
        }
        let sync = FileSyncStore(fileURL: root.appending(path: "sync.json"))
        for index in 1...7 {
            let task = FileSyncTask(name: "资源 \(index)", serverID: gateway.id, remotePath: "/src/\(index)",
                                    localPath: root.appending(path: "dst-\(index)").path, localBookmark: Data([1]), enabled: index < 5)
            XCTAssertTrue(sync.save(task))
        }
        let original = sync.tasks
        let dependencies = ServerDependencies(sync: sync)
        let impact = dependencies.impact(of: [gateway], in: [gateway] + servers)
        XCTAssertEqual(impact.items.count, 13)
        XCTAssertEqual(impact.enabledCount, 4)
        XCTAssertEqual(impact.filtered(by: "跳板 HOST-6").map(\.id), [.server(servers[5].id)])
        let last = try XCTUnwrap(original.first { $0.remotePath == "/src/7" })
        XCTAssertEqual(impact.filtered(by: "已暂停 dst-7").map(\.id), [.sync(last.id)])
        XCTAssertTrue(impact.filtered(by: "不存在").isEmpty)
        XCTAssertEqual(impact.filtered(by: " "), impact.items)
        let edit = UUID(), transfer = UUID()
        var routes: [WorkspaceEntry.Target] = []
        for location in [ServerImpactItem.Location.sync(last.id), .server(servers[5].id), .document(edit), .transfer(transfer)] {
            dependencies.locate(location) { routes.append($0) }
        }
        XCTAssertEqual(routes, [.sync(last.id), .server(servers[5].id), .document(edit), .transfer(transfer)])
        XCTAssertEqual(original, sync.tasks)
        XCTAssertTrue(sync.running.isEmpty)
        XCTAssertNil(sync.requestedReview)
    }

    func testChangingServerShowsLocalDeletionRiskForEnabledSyncOnly() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Server(name: "演示", host: "fixture.invalid", user: "test", credentialID: UUID())
        let sync = FileSyncStore(fileURL: root.appending(path: "sync.json"))
        let enabled = FileSyncTask(name: "同步", serverID: server.id, remotePath: "/data", localPath: root.appending(path: "data").path,
                                   localBookmark: Data([1]), deletesLocalFiles: true, historyPolicy: .init())
        var paused = enabled.duplicateDraft
        paused.localPath = root.appending(path: "paused").path
        paused.localBookmark = Data([2]); paused.enabled = false
        XCTAssertTrue(sync.save(enabled))
        XCTAssertTrue(sync.save(paused))
        let impact = ServerDependencies(sync: sync).impact(of: [server], in: [server])
        XCTAssertEqual(impact.deletionCount, 1)
        XCTAssertTrue(impact.warning(deleting: false).contains("删除新地址上不存在的本地文件"))
        XCTAssertFalse(impact.warning(deleting: true).contains("新地址"))
        XCTAssertEqual(impact.filtered(by: "历史版本已开启").count, 2)
    }

    func testQuickConnectParsesCommandsAndAddressesWithoutExecutingShellText() throws {
        for input in ["ssh admin@example.test -p 2222", "ssh -p2222 admin@example.test", "ssh://admin@example.test:2222"] {
            let address = try XCTUnwrap(QuickSSHAddress(input))
            XCTAssertEqual(address.host, "example.test")
            XCTAssertEqual(address.user, "admin")
            XCTAssertEqual(address.port, 2222)
        }
        XCTAssertEqual(QuickSSHAddress("admin@example.test")?.port, 22)
        XCTAssertEqual(QuickSSHAddress("ssh://dev@[2001:db8::1]:2022")?.host, "2001:db8::1")
        for input in ["ssh host whoami", "ssh -p 0 host", "ssh://user:secret@host", "ssh -o ProxyCommand=abc host", "ssh host;ls", "https://host/path"] {
            XCTAssertNil(QuickSSHAddress(input), input)
        }
    }

    func testAssetChangesPersistAndFailedWriteKeepsOriginalSelectionTargets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appendingPathComponent("servers.json"))
        let group = ServerGroup(name: "归档", order: 0)
        let servers = ["主机 A", "主机 B"].map { Server(name: $0, host: "example.test", user: "user", credentialID: UUID()) }
        try persistence.save(ServerLibrary(servers: servers, groups: [group]))
        let manager = ServerManager(persistence: persistence)
        for server in servers {
            try await manager.apply(.move(group.id), to: server)
            try await manager.apply(.favorite(true), to: server)
        }
        let saved = try persistence.loadOrMigrate()
        XCTAssertTrue(saved.servers.allSatisfy { $0.groupID == group.id })
        XCTAssertEqual(Set(saved.favoriteServerIDs), Set(servers.map(\.id)))
        try FileManager.default.removeItem(at: persistence.fileURL)
        try FileManager.default.createDirectory(at: persistence.fileURL, withIntermediateDirectories: false)
        do { try await manager.apply(.delete, to: servers[0]); XCTFail("Expected failure") } catch { }
        XCTAssertEqual(manager.servers.map(\.id), servers.map(\.id))
        XCTAssertTrue(manager.isFavorite(servers[0]))
    }

    func testFailedServerWriteRestoresEmptyPasswordAndRemovesNewCredential() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appendingPathComponent("servers.json"))
        let credential = SSHCredential(serverID: UUID(), authentication: .password)
        let original = Server(id: credential.serverID, name: "主机", host: "old.test", user: "test", credentialID: credential.id)
        try persistence.save(ServerLibrary(servers: [original], credentials: [credential]))
        var passwords = [original.id: ""]
        let store = SSHCredentialStore(storedPassword: { passwords[$0] }, savePassword: { passwords[$1] = $0 },
                                       deletePassword: { passwords[$0] = nil })
        let manager = ServerManager(persistence: persistence, credentialStore: store)
        let initial = manager.servers
        let backup = root.appendingPathComponent("saved.json")
        try files.moveItem(at: persistence.fileURL, to: backup)
        try files.createDirectory(at: persistence.fileURL, withIntermediateDirectories: false)

        var edited = original
        edited.host = "new.test"
        manager.update(edited, credential: credential, password: "replacement")
        XCTAssertNotNil(manager.presentedError)
        XCTAssertEqual(manager.servers, initial)
        XCTAssertEqual(passwords, [original.id: ""])

        let another = SSHCredential(serverID: UUID(), authentication: .password)
        let added = Server(id: another.serverID, name: "新主机", host: "another.test", user: "test", credentialID: another.id)
        manager.presentedError = nil
        manager.add(added, credential: another, password: "new")
        XCTAssertNotNil(manager.presentedError)
        XCTAssertEqual(manager.servers, initial)
        XCTAssertEqual(manager.credentials, [credential])
        XCTAssertEqual(passwords, [original.id: ""])

        try files.removeItem(at: persistence.fileURL)
        try files.moveItem(at: backup, to: persistence.fileURL)
        manager.update(edited, credential: credential, password: "replacement")
        XCTAssertEqual(try persistence.loadOrMigrate().servers.map(\.host), [edited.host])
        XCTAssertEqual(passwords, [original.id: "replacement"])
    }

    func testFailedPasswordUpdateLeavesOriginalServerAndCredentialUntouched() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appendingPathComponent("servers.json"))
        var credential = SSHCredential(serverID: UUID(), authentication: .agent)
        var server = Server(id: credential.serverID, name: "主机", host: "old.test", user: "test", credentialID: credential.id)
        try persistence.save(ServerLibrary(servers: [server], credentials: [credential]))
        let store = SSHCredentialStore(storedPassword: { _ in nil }, savePassword: { _, _ in throw CocoaError(.fileWriteNoPermission) },
                                       deletePassword: { _ in XCTFail("未写入密码时不应删除已有记录") })
        let manager = ServerManager(persistence: persistence, credentialStore: store)
        server.host = "new.test"
        credential.authentication = .password
        manager.update(server, credential: credential, password: "new")

        XCTAssertNotNil(manager.presentedError)
        let original = try persistence.loadOrMigrate()
        XCTAssertEqual(original.servers.first?.host, "old.test")
        XCTAssertEqual(manager.servers, original.servers)
        XCTAssertEqual(manager.credentials, original.credentials)
    }

    func testUnreadableServerLibraryCannotBeOverwrittenByAddingServer() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let damaged = Data("{\"servers\":[".utf8)
        try damaged.write(to: fileURL)
        let store = SSHCredentialStore(storedPassword: { _ in XCTFail(); return nil },
                                       savePassword: { _, _ in XCTFail() }, deletePassword: { _ in XCTFail() })
        let manager = ServerManager(persistence: ServerPersistence(fileURL: fileURL), credentialStore: store)
        XCTAssertNotNil(manager.presentedError)
        manager.presentedError = nil
        let credential = SSHCredential(serverID: UUID(), authentication: .password)
        let server = Server(id: credential.serverID, name: "主机", host: "new.test", user: "test", credentialID: credential.id)
        manager.add(server, credential: credential, password: "test")
        XCTAssertNotNil(manager.presentedError)
        XCTAssertTrue(manager.servers.isEmpty)
        XCTAssertEqual(try Data(contentsOf: fileURL), damaged)
    }

    func testEditorKeepsTagsAndCredentialsUnchangedOnKeychainReadFailureThenRetries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appendingPathComponent("servers.json"))
        let tag = ServerTag(name: "Linux")
        try persistence.save(ServerLibrary(tags: [tag]))
        let credential = SSHCredential(serverID: UUID(), authentication: .password)
        let server = Server(id: credential.serverID, name: "主机", host: "example.test", user: "test", credentialID: credential.id)
        var reads = 0
        var writes = 0
        let store = SSHCredentialStore(storedPassword: { _ in
            reads += 1
            if reads == 1 { throw CocoaError(.fileReadNoPermission) }
            return nil
        }, savePassword: { _, _ in writes += 1 }, deletePassword: { _ in XCTFail() })
        let manager = ServerManager(persistence: persistence, credentialStore: store)
        let names = [" linux ", "新标签", "Linux", " "]
        XCTAssertThrowsError(try manager.saveServer(server, credential: credential, password: "test", adding: true, tagNames: names))
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(manager.servers.isEmpty)
        XCTAssertEqual(manager.tags, [tag])
        XCTAssertEqual(try persistence.loadOrMigrate().tags, [tag])
        XCTAssertNil(manager.presentedError, "编辑失败应由编辑器直接显示，不应在关闭后再弹出提示")

        let saved = try manager.saveServer(server, credential: credential, password: "test", adding: true, tagNames: names)
        let loaded = try persistence.loadOrMigrate()
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(loaded.tags.map(\.name), ["Linux", "新标签"])
        XCTAssertEqual(loaded.tags, manager.tags)
        XCTAssertEqual(saved.tagIDs, loaded.tags.map(\.id))
        XCTAssertEqual(loaded.servers.first?.tagIDs, saved.tagIDs)
        XCTAssertEqual(manager.servers, [saved])
    }

    func testFailedPasswordRollbackWarnsAboutKeychainWithoutExposingPasswords() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appendingPathComponent("servers.json"))
        let credential = SSHCredential(serverID: UUID(), authentication: .password)
        var server = Server(id: credential.serverID, name: "主机", host: "old.test", user: "test", credentialID: credential.id)
        try persistence.save(ServerLibrary(servers: [server], credentials: [credential]))
        var writes = 0
        let store = SSHCredentialStore(storedPassword: { _ in "old-value" }, savePassword: { password, _ in
            writes += 1
            if password == "old-value" { throw ServerPresentedError(password) }
        }, deletePassword: { _ in XCTFail() })
        let manager = ServerManager(persistence: persistence, credentialStore: store)
        try files.removeItem(at: persistence.fileURL)
        try files.createDirectory(at: persistence.fileURL, withIntermediateDirectories: false)
        server.host = "new.test"
        manager.update(server, credential: credential, password: "new-value")
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(manager.servers.first?.host, "old.test")
        let message = try XCTUnwrap(manager.presentedError?.message)
        XCTAssertTrue(message.contains("未能恢复钥匙串"))
        XCTAssertFalse(message.contains("old-value"))
        XCTAssertFalse(message.contains("new-value"))
    }

    func testPasswordDeleteFailureLeavesServerAvailableForRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appendingPathComponent("servers.json"))
        let credential = SSHCredential(serverID: UUID(), authentication: .password)
        let server = Server(id: credential.serverID, name: "主机", host: "example.test", user: "test", credentialID: credential.id)
        try persistence.save(ServerLibrary(servers: [server], credentials: [credential]))
        var attempts = 0
        let store = SSHCredentialStore(storedPassword: { _ in "" }, savePassword: { _, _ in XCTFail() }, deletePassword: { _ in
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileWriteNoPermission) }
        })
        let manager = ServerManager(persistence: persistence, credentialStore: store)
        do { try await manager.apply(.delete, to: server); XCTFail() } catch {}
        XCTAssertEqual(manager.servers.first?.id, server.id)
        XCTAssertEqual(try persistence.loadOrMigrate().servers.first?.id, server.id)
        try await manager.apply(.delete, to: server)
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(manager.servers.isEmpty)
        XCTAssertTrue(try persistence.loadOrMigrate().servers.isEmpty)
    }

    func testBatchDuplicateRetriesOnlyFailedServerAndRollsBackItsCredential() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appendingPathComponent("servers.json"))
        let backup = root.appendingPathComponent("saved.json")
        let key = SSHCredential(serverID: UUID(), authentication: .sshKey, keyPath: "test-key", keyBookmark: Data([1, 2]))
        let secret = SSHCredential(serverID: UUID(), authentication: .password)
        let first = Server(id: key.serverID, name: "主机 A", host: "a.example.test", user: "test", port: 2201, credentialID: key.id)
        let second = Server(id: secret.serverID, name: "主机 B", host: "b.example.test", user: "test", credentialID: secret.id, jumpHostID: first.id)
        try persistence.save(ServerLibrary(servers: [first, second], credentials: [key, secret]))
        var passwords = [second.id: ""]
        var removed: [UUID] = []
        let credentials = SSHCredentialStore(storedPassword: { passwords[$0] }, savePassword: { passwords[$1] = $0 }, deletePassword: {
            removed.append($0)
            passwords.removeValue(forKey: $0)
        })
        let manager = ServerManager(persistence: persistence, credentialStore: credentials)
        let batch = AppBatchOperation<UUID>()
        var blockSecondWrite = true
        var completed = Set<UUID>()
        batch.run(ids: [first.id, second.id], title: "复制服务器", operation: { id in
            if id == second.id && blockSecondWrite {
                try files.moveItem(at: persistence.fileURL, to: backup)
                try files.createDirectory(at: persistence.fileURL, withIntermediateDirectories: false)
            }
            try await manager.apply(.duplicate, to: id == first.id ? first : second)
        }, completion: { completed = $0 })
        while batch.running { await Task.yield() }
        XCTAssertEqual(completed, [first.id])
        XCTAssertTrue(batch.canRetry)
        XCTAssertEqual(manager.servers.map(\.name), [first.name, second.name, "主机 A 副本"])
        XCTAssertEqual(manager.credentials.count, 3)
        XCTAssertEqual(passwords, [second.id: ""])
        XCTAssertEqual(removed.count, 1)
        XCTAssertFalse(manager.servers.contains { removed.contains($0.id) })

        try files.removeItem(at: persistence.fileURL)
        try files.moveItem(at: backup, to: persistence.fileURL)
        blockSecondWrite = false
        batch.retry()
        while batch.running { await Task.yield() }
        XCTAssertEqual(completed, [second.id])
        XCTAssertFalse(batch.canRetry)
        let saved = try persistence.loadOrMigrate()
        XCTAssertEqual(saved.servers.map(\.name), [first.name, second.name, "主机 A 副本", "主机 B 副本"])
        XCTAssertEqual(Set(saved.servers.map(\.id)).count, 4)
        XCTAssertEqual(Set(saved.credentials.map(\.id)).count, 4)
        let keyCopy = try XCTUnwrap(saved.servers.first { $0.name == "主机 A 副本" })
        let secretCopy = try XCTUnwrap(saved.servers.first { $0.name == "主机 B 副本" })
        XCTAssertEqual(keyCopy.port, first.port)
        XCTAssertEqual(secretCopy.jumpHostID, first.id)
        XCTAssertEqual(manager.credential(for: keyCopy)?.keyBookmark, key.keyBookmark)
        XCTAssertEqual(passwords, [second.id: "", secretCopy.id: ""])
    }

    func testEditorPresentationKeepsExistingServer() {
        let server = Server(name: "Production", host: "192.0.2.10", user: "deploy", credentialID: UUID())
        let presentation = ServerEditorPresentation(server: server)

        XCTAssertEqual(presentation.server, server)
        XCTAssertNotEqual(presentation.id, ServerEditorPresentation(server: server).id)
    }

    func testNewEditorPresentationDoesNotReuseEditedServer() {
        var presentation = ServerEditorPresentation(
            server: Server(name: "Production", host: "192.0.2.10", user: "deploy", credentialID: UUID())
        )
        let previousID = presentation.id
        presentation = ServerEditorPresentation()

        XCTAssertNil(presentation.server)
        XCTAssertNotEqual(presentation.id, previousID)
    }

    func testEmptyPasswordCanBeSavedUpdatedAndDuplicated() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-empty-password-\(UUID().uuidString).json")
        let manager = ServerManager(persistence: ServerPersistence(fileURL: fileURL))
        let serverID = UUID()
        let credential = SSHCredential(serverID: serverID, authentication: .password)
        let server = Server(id: serverID, name: "Empty password", host: "localhost", user: "test", credentialID: credential.id)
        defer {
            for savedServer in manager.servers {
                RunnerServerCredentialStore.deletePassword(for: savedServer.id)
            }
            try? FileManager.default.removeItem(at: fileURL)
        }

        manager.add(server, credential: credential, password: "")
        XCTAssertNil(manager.presentedError)
        XCTAssertEqual(try RunnerServerCredentialStore.password(for: server.id), "")

        manager.update(server, credential: credential, password: "previous-password")
        manager.update(server, credential: credential, password: nil)
        XCTAssertEqual(try RunnerServerCredentialStore.password(for: server.id), "previous-password")

        manager.update(server, credential: credential, password: "")
        XCTAssertNil(manager.presentedError)
        XCTAssertEqual(try RunnerServerCredentialStore.password(for: server.id), "")

        manager.duplicate(server)
        let duplicate = try XCTUnwrap(manager.servers.last)
        XCTAssertNotEqual(duplicate.id, server.id)
        XCTAssertEqual(try RunnerServerCredentialStore.password(for: duplicate.id), "")
    }

    func testMissingPasswordStillThrows() {
        XCTAssertThrowsError(try RunnerServerCredentialStore.password(for: UUID()))
    }

    func testServerLibraryRoundTrip() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-servers-\(UUID().uuidString).json")
        let persistence = ServerPersistence(fileURL: fileURL)
        let group = ServerGroup(name: "生产环境", order: 0)
        let tag = ServerTag(name: "Linux")
        let credential = SSHCredential(serverID: UUID(), authentication: .agent)
        let server = Server(
            name: "Ubuntu Server",
            host: "172.16.5.101",
            user: "lyu",
            groupID: group.id,
            tagIDs: [tag.id],
            credentialID: credential.id
        )

        try persistence.save(ServerLibrary(
            servers: [server],
            groups: [group],
            tags: [tag],
            credentials: [credential]
        ))
        let loaded = try persistence.loadOrMigrate()

        XCTAssertEqual(loaded.servers.first?.id, server.id)
        XCTAssertEqual(loaded.servers.first?.name, server.name)
        XCTAssertEqual(loaded.servers.first?.host, server.host)
        XCTAssertEqual(loaded.servers.first?.groupID, group.id)
        XCTAssertEqual(loaded.servers.first?.tagIDs, [tag.id])
        XCTAssertEqual(loaded.groups, [group])
        XCTAssertEqual(loaded.tags, [tag])
        XCTAssertEqual(loaded.credentials, [credential])
        try? FileManager.default.removeItem(at: fileURL)
    }

    func testLegacyRunnerServersMigrateWithStableIDs() throws {
        let identifier = UUID()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-server-migration-\(UUID().uuidString)", isDirectory: true)
        let legacyURL = directory.appendingPathComponent("runner-library.json")
        let serverURL = directory.appendingPathComponent("server-manager.json")
        let legacyPersistence = RunnerPersistence(fileURL: legacyURL)
        let legacy = RunnerServer(
            id: identifier,
            name: "Legacy Host",
            host: "10.0.0.8",
            username: "deploy",
            authentication: .sshKey,
            keyPath: "/tmp/id_ed25519"
        )
        try legacyPersistence.save(RunnerLibrary(servers: [legacy]))

        let persistence = ServerPersistence(fileURL: serverURL, legacyPersistence: legacyPersistence)
        let migrated = try persistence.loadOrMigrate()

        XCTAssertEqual(migrated.servers.first?.id, identifier)
        XCTAssertEqual(migrated.servers.first?.user, "deploy")
        XCTAssertEqual(migrated.credentials.first?.serverID, identifier)
        XCTAssertEqual(migrated.credentials.first?.authentication, .sshKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: serverURL.path))
        try? FileManager.default.removeItem(at: directory)
    }

    func testSSHConfigurationImportSkipsWildcardsAndDuplicates() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-ssh-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let libraryURL = directory.appendingPathComponent("server-manager.json")
        let configURL = directory.appendingPathComponent("config")
        let config = """
        Host production
          HostName 10.0.0.8
          User deploy
          Port 2202
          IdentityFile ~/.ssh/id_ed25519

        Host *
          ServerAliveInterval 60
        """
        try Data(config.utf8).write(to: configURL)

        let manager = ServerManager(persistence: ServerPersistence(fileURL: libraryURL))
        manager.importSSHConfiguration(from: configURL)
        manager.importSSHConfiguration(from: configURL)

        XCTAssertEqual(manager.servers.count, 1)
        XCTAssertEqual(manager.servers.first?.name, "production")
        XCTAssertEqual(manager.servers.first?.host, "10.0.0.8")
        XCTAssertEqual(manager.servers.first?.user, "deploy")
        XCTAssertEqual(manager.servers.first?.port, 2202)
        XCTAssertEqual(manager.credentials.first?.authentication, .sshKey)
        XCTAssertTrue(manager.credentials.first?.keyPath.hasSuffix("/.ssh/id_ed25519") == true)
        try? FileManager.default.removeItem(at: directory)
    }

    func testFavoritesAndGroupMovePersist() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-server-organizing-\(UUID().uuidString).json")
        let persistence = ServerPersistence(fileURL: fileURL)
        let manager = ServerManager(persistence: persistence)
        let group = manager.createGroup(named: "Development")!
        let credential = SSHCredential(serverID: UUID(), authentication: .agent)
        let server = Server(name: "Web Server", host: "10.0.0.10", user: "dev", credentialID: credential.id)

        manager.add(server, credential: credential, password: nil)
        manager.move(server, to: group.id)
        manager.toggleFavorite(server)

        let restored = ServerManager(persistence: persistence)
        XCTAssertEqual(restored.servers.first?.groupID, group.id)
        XCTAssertTrue(restored.favoriteServerIDs.contains(server.id))
        try? FileManager.default.removeItem(at: fileURL)
    }

    func testTerminalFailureClearsMetricsAndSupersedesAnInFlightSuccess() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        let credential = SSHCredential(serverID: UUID(), authentication: .agent)
        let server = Server(id: credential.serverID, name: "主机", host: "test.invalid", user: "dev", credentialID: credential.id)
        try persistence.save(ServerLibrary(servers: [server], credentials: [credential]))
        var beforeSSHReturns: (() -> Void)?
        let manager = ServerManager(persistence: persistence, runProbe: { executable, _, _ in
            if executable == "/usr/bin/nc" { return ProcessResult(status: 0, output: "") }
            beforeSSHReturns?()
            return ProcessResult(status: 0, output: "__INCHSPACE_OS__|Linux|ubuntu|debian\n__INCHSPACE_METRICS__|12|34|56")
        })
        await manager.refreshStatus(for: server)
        XCTAssertEqual(manager.statuses[server.id]?.cpuPercent, 12)
        let failure = try XCTUnwrap(manager.terminalFailureHandler(for: server))
        failure()
        let failed = try XCTUnwrap(manager.statuses[server.id])
        XCTAssertEqual(failed.availability, .connectionFailed)
        XCTAssertNil(failed.cpuPercent)
        XCTAssertNil(failed.memoryPercent)
        XCTAssertNil(failed.diskPercent)
        beforeSSHReturns = failure
        await manager.refreshStatus(for: server)
        XCTAssertEqual(manager.statuses[server.id]?.availability, .connectionFailed)
        beforeSSHReturns = nil
        await manager.refreshStatus(for: server)
        XCTAssertEqual(manager.statuses[server.id]?.availability, .online)
    }

    func testChangedCredentialsOrJumpHostInvalidatePendingChecksAndTerminalCallbacks() async throws {
        enum Change: CaseIterable { case credential, editGateway, deleteGateway }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        let store = SSHCredentialStore(storedPassword: { _ in nil })
        for change in Change.allCases {
            var credential = SSHCredential(serverID: UUID(), authentication: .agent)
            let jump = SSHCredential(serverID: UUID(), authentication: .agent)
            var gateway = Server(id: jump.serverID, name: "跳板", host: "jump.invalid", user: "dev", credentialID: jump.id)
            let server = Server(id: credential.serverID, name: "主机", host: "test.invalid", user: "dev",
                                credentialID: credential.id, jumpHostID: gateway.id)
            try persistence.save(ServerLibrary(servers: [gateway, server], credentials: [jump, credential]))
            var beforeSSHReturns: (() -> Void)?
            let manager = ServerManager(persistence: persistence, credentialStore: store, runProbe: { executable, arguments, _ in
                XCTAssertEqual(executable, "/usr/bin/ssh")
                XCTAssertTrue(arguments.contains("-J"))
                XCTAssertTrue(arguments.contains(gateway.endpoint))
                beforeSSHReturns?()
                return ProcessResult(status: 0, output: "__INCHSPACE_OS__|Linux|ubuntu|debian")
            })
            let failure = try XCTUnwrap(manager.terminalFailureHandler(for: server))
            beforeSSHReturns = { [weak manager] in
                switch change {
                case .credential:
                    credential.authentication = .password
                    manager?.update(server, credential: credential, password: nil)
                case .editGateway:
                    gateway.host = "changed.invalid"
                    manager?.update(gateway, credential: jump, password: nil)
                case .deleteGateway: manager?.delete(gateway)
                }
            }
            await manager.refreshStatus(for: server)
            XCTAssertNil(manager.presentedError)
            XCTAssertNil(manager.statuses[server.id], "\(change)")
            failure()
            XCTAssertNil(manager.statuses[server.id], "\(change)")
        }
    }

    func testCommonRemoteSystemsAreDetectedFromProbeValues() {
        XCTAssertEqual(ServerManager.detectSystem(kernel: "Linux", identifier: "ubuntu", like: "debian"), .ubuntu)
        XCTAssertEqual(ServerManager.detectSystem(kernel: "Linux", identifier: "rocky", like: "rhel,centos,fedora"), .rockyLinux)
        XCTAssertEqual(ServerManager.detectSystem(kernel: "Linux", identifier: "alpine", like: "none"), .alpineLinux)
        XCTAssertEqual(ServerManager.detectSystem(kernel: "Linux", identifier: "arch", like: "none"), .archLinux)
        XCTAssertEqual(ServerManager.detectSystem(kernel: "Darwin", identifier: "unknown", like: "none"), .macOS)
        XCTAssertEqual(ServerManager.detectSystem(kernel: "FreeBSD", identifier: "unknown", like: "none"), .freeBSD)
    }
}
