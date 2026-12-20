import XCTest
@testable import inchspace

@MainActor
final class RemoteFileWorkspaceTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let first = Server(name: "First", host: "first.test", user: "dev", credentialID: UUID())
    private let second = Server(name: "Second", host: "second.test", user: "dev", credentialID: UUID())
    private var local: URL { root.appending(path: "local") }
    private var remote: URL { root.appending(path: "remote") }
    private var knownHosts: URL { root.appending(path: "known_hosts") }

    // Use a private trust store and fake the SSH login. All SFTP commands run over local pipes.
    private func makeWorkspace(_ servers: [Server], trusted: Bool = true) throws -> (RemoteFileWorkspace, ServerManager) {
        for folder in [local, remote] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary(servers: servers))
        let manager = ServerManager(persistence: persistence)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defaults.set(local.path, forKey: "remoteFiles.lastLocalPath")
        if trusted {
            let lines = servers.map { "\($0.host) ssh-ed25519 fixture\n" }.joined()
            try Data(lines.utf8).write(to: knownHosts)
        }
        let transport = SFTPTransport(knownHostsURL: knownHosts, password: { _ in throw RemoteFileError.noServer }, run: { exe, args, _, _, _ in
            if exe == "/usr/bin/ssh-keyscan" { return ProcessResult(status: 0, output: "\(try XCTUnwrap(args.last)) ssh-ed25519 fixture\n") }
            if exe == "/usr/bin/ssh-keygen" { return ProcessResult(status: 0, output: "256 SHA256:fixture (ED25519)") }
            if let config = args.first(where: { $0.hasPrefix("KnownHostsCommand=") }) {
                let script = String(config.split(separator: " ")[1])
                try Data("ssh-ed25519 target\n".utf8).write(to: URL(fileURLWithPath: script + ".key"))
                return ProcessResult(status: 255, output: "Host key verification failed")
            }
            return ProcessResult(status: 0, output: "")
        })
        let home = remote.path
        let workspace = RemoteFileWorkspace(defaults: defaults) { suffix, jump in
            RemoteFileService(controlSuffix: suffix, jumpHost: jump, transport: transport) { commands, token in
                if commands == "pwd\n" { return ProcessResult(status: 0, output: "Remote working directory: \(home)\n") }
                return try await OpenSSHProcess.run(executable: "/usr/bin/sftp", arguments: ["-q", "-b", "-", "-D", "/usr/libexec/sftp-server"],
                                                    input: Data(commands.utf8), environment: RemoteFileService.sftpEnvironment, cancellation: token)
            }
        }
        addTeardownBlock { [root] in
            UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
            try FileManager.default.removeItem(at: root)
        }
        return (workspace, manager)
    }

    private func wait(until ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw RemoteFileError.timeout
    }

    func testReusingAndNavigatingSavedConnectionsPreservesEachTabsSelections() async throws {
        let (workspace, manager) = try makeWorkspace([first, second])
        defer { workspace.disconnectAll() }
        let directory = remote.appending(path: "another folder")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let localFile = local.appending(path: "a.txt")
        try Data("a".utf8).write(to: localFile)
        let initial = workspace.active
        workspace.open(first, in: manager)
        try await wait { initial.remoteItems.count == 1 }
        let generation = initial.connectionGeneration
        initial.selectedRemoteIDs = [directory.path]
        initial.selectedLocalIDs = [localFile.path]
        initial.showsLocalPane = false
        workspace.open(second, in: manager, directory: directory.path)
        let other = workspace.active
        try await wait { other.remotePath == directory.path }
        XCTAssertEqual(workspace.tabs.count, 2)
        XCTAssertNotEqual(generation, other.connectionGeneration)
        XCTAssertTrue(initial.transfers === other.transfers)
        XCTAssertTrue(initial.editor !== other.editor)
        other.navigateLocal(to: directory.path)
        XCTAssertTrue(other.selectedRemoteIDs.isEmpty)
        workspace.open(first, in: manager)
        XCTAssertTrue(workspace.active === initial)
        XCTAssertEqual(initial.connectionGeneration, generation)
        XCTAssertEqual(initial.localPath, local.path)
        XCTAssertEqual(initial.remotePath, remote.path)
        XCTAssertEqual(initial.selectedRemoteIDs, [directory.path])
        XCTAssertEqual(initial.selectedLocalIDs, [localFile.path])
        XCTAssertFalse(initial.showsLocalPane)
        workspace.selectRelative(-1)
        XCTAssertTrue(workspace.active === other)
        XCTAssertEqual(other.localPath, directory.path)
        workspace.open(first, in: manager, directory: directory.path)
        try await wait { initial.remotePath == directory.path }
        XCTAssertTrue(initial.selectedRemoteIDs.isEmpty)
        XCTAssertEqual(initial.connectionGeneration, generation)
        XCTAssertEqual(workspace.tabs.count, 2)
    }

    func testBackgroundUploadRefreshesOnlyItsOwnDirectoryAndSharedDownloadUpdatesLocalPane() async throws {
        let (workspace, manager) = try makeWorkspace([first, second])
        defer { workspace.disconnectAll() }
        let file = local.appending(path: "example.conf")
        let data = Data("[server]\nport=22".utf8)
        try data.write(to: file)
        workspace.open(first, in: manager)
        let original = workspace.active
        try await wait { original.connectionState == .connected && !original.isRemoteLoading }
        workspace.open(second, in: manager)
        let other = workspace.active
        try await wait { other.connectionState == .connected && !other.isRemoteLoading }
        original.uploadURLs([file], to: remote.path, generation: original.connectionGeneration)
        try await wait { original.remoteItems.count == 1 }
        let uploaded = try XCTUnwrap(workspace.transfers.transfers.first)
        XCTAssertTrue(uploaded.isResumable)
        XCTAssertEqual(uploaded.state, .completed)
        XCTAssertTrue(workspace.owner(of: uploaded) === original)
        XCTAssertEqual(uploaded.serverName, first.name)
        XCTAssertTrue(other.remoteItems.isEmpty)
        XCTAssertTrue(workspace.active === other)
        try FileManager.default.removeItem(at: file)
        other.refreshLocal()
        original.download(original.remoteItems)
        try await wait { workspace.transfers.transfers.count == 2 && workspace.transfers.transfers.first?.state == .completed }
        XCTAssertTrue(other.localItems.contains { $0.path == file.path })
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testClosingAPausedTabRequiresConfirmationAndCannotCancelAnotherTabsTransfer() async throws {
        let (workspace, manager) = try makeWorkspace([first, second])
        defer { workspace.disconnectAll() }
        try Data("content".utf8).write(to: remote.appending(path: "archive"))
        workspace.open(first, in: manager)
        let original = workspace.active
        workspace.open(second, in: manager)
        let other = workspace.active
        try await wait { original.remoteItems.count == 1 && other.remoteItems.count == 1 }
        let queue = workspace.transfers
        original.download(original.remoteItems)
        let transfer = try XCTUnwrap(queue.transfers.first)
        queue.pause(transfer.id)
        XCTAssertEqual(queue.transfers.first?.state, .paused)
        let tools = AIChatRemoteTools(model: workspace)
        XCTAssertTrue(try tools.targets(for: .cancelTransfer).isEmpty)
        workspace.select(original)
        let approval = try XCTUnwrap(tools.targets(for: .cancelTransfer).first)
        workspace.select(other)
        other.download(other.remoteItems)
        let reserved = try XCTUnwrap(other.pendingConflict)
        XCTAssertTrue(reserved.isReserved)
        other.resolveConflict(.replace, id: reserved.id)
        XCTAssertEqual(queue.transfers.count, 1)
        other.resolveConflict(.keepBoth, id: reserved.id)
        other.conflictSheetDismissed()
        let otherID = try XCTUnwrap(queue.transfers.first?.id)
        XCTAssertEqual(queue.transfers.first?.destination, local.appending(path: "archive 2").path)
        workspace.requestClose(original)
        XCTAssertTrue(workspace.pendingClose === original)
        XCTAssertEqual(workspace.tabs.count, 2)
        do {
            _ = try await tools.execute(.cancelTransfer, target: approval)
            XCTFail("A stale selection must not cancel a different tab's job")
        } catch AIChatToolError.staleTarget {}
        workspace.close(original)
        let disconnected = try XCTUnwrap(queue.transfers.first { $0.id == transfer.id })
        XCTAssertTrue(disconnected.awaitingConnection)
        XCTAssertEqual(disconnected.state, .paused)
        XCTAssertNil(workspace.owner(of: disconnected))
        XCTAssertTrue(try tools.targets(for: .cancelTransfer).allSatisfy { $0 != approval })
        XCTAssertFalse(queue.canRetry(transfer.id))
        try await wait { queue.transfers.first { $0.id == otherID }?.state == .completed }
        XCTAssertTrue(workspace.active === other)
        workspace.requestClose(other)
        XCTAssertEqual(workspace.tabs.count, 1)
        XCTAssertNil(workspace.active.selectedServer)
        XCTAssertFalse(workspace.active === other)
    }

    func testJumpTrustRetainsDirectoryAndEditsToTheGatewayInvalidateOnlyItsOriginalRoute() async throws {
        var target = second
        target.jumpHostID = first.id
        let (workspace, manager) = try makeWorkspace([first, target], trusted: false)
        defer { workspace.disconnectAll() }
        let tab = workspace.active
        tab.requestConnection(to: target, credential: nil)
        XCTAssertNotNil(tab.presentedError)
        XCTAssertNil(tab.selectedServer)
        tab.presentedError = nil
        workspace.open(target, in: manager, directory: local.path)
        for label in ["跳板机", "目标服务器"] {
            try await wait { tab.pendingTrust != nil }
            let pending = try XCTUnwrap(tab.pendingTrust)
            XCTAssertTrue(pending.host.contains(label))
            tab.trustAndConnect(pending, server: target, credential: nil)
        }
        try await wait { tab.connectionState == .connected && tab.remotePath == self.local.path }
        XCTAssertEqual(tab.selectedJumpHost?.server.id, first.id)
        XCTAssertEqual(tab.currentServer(in: manager)?.id, target.id)
        XCTAssertNil(tab.syncDraft)
        var changed = first
        changed.host = "changed.test"
        manager.update(changed, credential: SSHCredential(id: changed.credentialID, serverID: changed.id, authentication: .agent), password: nil)
        XCTAssertNil(tab.currentServer(in: manager))
        workspace.open(target, in: manager)
        try await wait { workspace.active.pendingTrust != nil }
        XCTAssertTrue(workspace.active !== tab)
        XCTAssertEqual(workspace.active.selectedJumpHost?.server.host, changed.host)
        XCTAssertEqual(tab.selectedJumpHost?.server.host, first.host)
        XCTAssertEqual(tab.connectionState, .connected)
    }
}
