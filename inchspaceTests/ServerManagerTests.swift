import XCTest
@testable import inchspace

@MainActor
final class ServerManagerTests: XCTestCase {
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

    func testCommonRemoteSystemsAreDetectedFromProbeValues() {
        XCTAssertEqual(ServerManager.detectSystem(kernel: "Linux", identifier: "ubuntu", like: "debian"), .ubuntu)
        XCTAssertEqual(ServerManager.detectSystem(kernel: "Linux", identifier: "rocky", like: "rhel,centos,fedora"), .rockyLinux)
        XCTAssertEqual(ServerManager.detectSystem(kernel: "Linux", identifier: "alpine", like: "none"), .alpineLinux)
        XCTAssertEqual(ServerManager.detectSystem(kernel: "Linux", identifier: "arch", like: "none"), .archLinux)
        XCTAssertEqual(ServerManager.detectSystem(kernel: "Darwin", identifier: "unknown", like: "none"), .macOS)
        XCTAssertEqual(ServerManager.detectSystem(kernel: "FreeBSD", identifier: "unknown", like: "none"), .freeBSD)
    }
}
