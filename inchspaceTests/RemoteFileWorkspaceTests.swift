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
        let manager = ServerManager(persistence: persistence, credentialStore: SSHCredentialStore(
            storedPassword: { _ in nil }, savePassword: { _, _ in XCTFail() }, deletePassword: { _ in XCTFail() }))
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
        let workspace = RemoteFileWorkspace(defaults: defaults, recoveryDirectory: root.appending(path: "recovery"), makeEditor: { [root] in
            RemoteFileEditor(root: root.appending(path: "edits")) { _ in }
        }) { suffix, jump in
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

    func testImmediateCloseAndDisconnectDetectTheLastAtomicSaveWithoutPublishing() async throws {
        let (workspace, manager) = try makeWorkspace([first])
        defer { workspace.disconnectAll() }
        let file = remote.appending(path: "notes.txt")
        try Data("server".utf8).write(to: file)
        workspace.open(first, in: manager)
        let tab = workspace.active
        try await wait { tab.remoteItems.count == 1 }
        tab.edit(try XCTUnwrap(tab.remoteItems.first), in: manager)
        let document = try XCTUnwrap(tab.editor.selected)
        await document.task?.value
        try Data("local".utf8).write(to: document.url, options: .atomic)
        workspace.requestClose(tab)
        try await wait { workspace.pendingClose === tab }
        XCTAssertTrue(document.pending && workspace.active === tab)
        workspace.pendingClose = nil
        try Data("server".utf8).write(to: document.url, options: .atomic)
        await tab.editor.checkForChanges()
        XCTAssertFalse(document.pending)
        try Data("local again".utf8).write(to: document.url, options: .atomic)
        tab.requestConnection(to: nil, credential: nil)
        try await wait { tab.pendingConnectionChange != nil }
        XCTAssertEqual(tab.connectionState, .connected)
        XCTAssertEqual(try Data(contentsOf: file), Data("server".utf8))
        tab.pendingConnectionChange = nil
        workspace.requestClose(tab)
        try await wait { workspace.pendingClose === tab }
        workspace.close(tab)
        XCTAssertEqual(try Data(contentsOf: document.url), Data("local again".utf8))
        XCTAssertEqual(try Data(contentsOf: file), Data("server".utf8))
    }

    func testLaterSaveNeedsNewApprovalBeforeFinishingDisconnectingOrClosing() async throws {
        let (workspace, manager) = try makeWorkspace([first])
        defer { workspace.disconnectAll() }
        let file = remote.appending(path: "document.txt")
        try Data("server".utf8).write(to: file)
        workspace.open(first, in: manager)
        let tab = workspace.active
        try await wait { tab.remoteItems.count == 1 }
        tab.edit(try XCTUnwrap(tab.remoteItems.first), in: manager)
        let document = try XCTUnwrap(tab.editor.selected)
        await document.task?.value
        try Data("first".utf8).write(to: document.url, options: .atomic)
        tab.editor.requestFinish(document)
        try await wait { tab.editor.pendingFinish === document }
        tab.editor.pendingFinish = nil
        tab.requestConnection(to: nil, credential: nil)
        try await wait { tab.pendingConnectionChange != nil }
        let initial = try XCTUnwrap(tab.pendingConnectionChange)
        try Data("second".utf8).write(to: document.url, options: .atomic)
        tab.confirmConnectionChange(initial)
        try await wait { tab.pendingConnectionChange != nil }
        XCTAssertNotEqual(tab.pendingConnectionChange?.edits, initial.edits)
        XCTAssertEqual(tab.connectionState, .connected)
        tab.pendingConnectionChange = nil
        workspace.requestClose(tab)
        try await wait { workspace.pendingClose === tab }
        let firstClose = try XCTUnwrap(workspace.closeReview)
        try Data("third".utf8).write(to: document.url, options: .atomic)
        workspace.confirmClose(firstClose)
        try await wait { workspace.pendingClose === tab }
        let secondClose = try XCTUnwrap(workspace.closeReview)
        XCTAssertNotEqual(secondClose.edits, firstClose.edits)
        XCTAssertEqual(tab.connectionState, .connected)
        workspace.confirmClose(secondClose)
        try await wait { workspace.active !== tab }
        XCTAssertEqual(try Data(contentsOf: document.url), Data("third".utf8))
        XCTAssertEqual(try Data(contentsOf: file), Data("server".utf8))
    }

    func testServerReviewIncludesALocalEditMadeImmediatelyBeforeConfirmation() async throws {
        let (workspace, manager) = try makeWorkspace([first])
        defer { workspace.disconnectAll() }
        let file = remote.appending(path: "server.txt")
        try Data("server".utf8).write(to: file)
        workspace.open(first, in: manager)
        let tab = workspace.active
        try await wait { tab.remoteItems.count == 1 }
        tab.edit(try XCTUnwrap(tab.remoteItems.first), in: manager)
        let document = try XCTUnwrap(tab.editor.selected)
        await document.task?.value
        let dependencies = ServerDependencies(files: workspace)
        let before = await dependencies.checkedImpact(of: [first], in: manager.servers)
        XCTAssertFalse(before.items.contains { $0.id == .document(document.id) })
        try Data("not uploaded".utf8).write(to: document.url, options: .atomic)
        let after = await dependencies.checkedImpact(of: [first], in: manager.servers)
        XCTAssertTrue(after.items.contains { $0.id == .document(document.id) && $0.canLocate })
        XCTAssertNotEqual(before, after)
        XCTAssertTrue(document.pending && document.canUpload)
        XCTAssertEqual(try Data(contentsOf: file), Data("server".utf8))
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

    func testMacLinkRequiresHostTrustThenOperatesOnTheRemoteHomeOnly() async throws {
        let (workspace, manager) = try makeWorkspace([], trusted: false)
        defer { workspace.disconnectAll() }
        let device = try MacLinkDevice(name: "书房", host: "Studio.local.", share: "访达共享").validated()
        var draft = try XCTUnwrap(ServerEditorPresentation(macName: device.title, host: device.host).macDraft)
        draft.user = "alex"
        let login = SSHCredential(id: draft.credentialID, serverID: draft.id, authentication: .agent)
        try manager.saveServer(draft, credential: login, password: nil, adding: true)
        let server = try XCTUnwrap(device.logins(in: manager).first)
        let tab = workspace.active
        workspace.open(server, in: manager, directory: "~")
        try await wait { tab.pendingTrust != nil }
        let trust = try XCTUnwrap(tab.pendingTrust)
        XCTAssertEqual(trust.host, device.host)
        XCTAssertTrue(tab.remoteItems.isEmpty)
        tab.trustAndConnect(trust, server: server, credential: login)
        try await wait { tab.connectionState == .connected && !tab.isRemoteLoading }
        XCTAssertEqual(tab.remotePath, remote.path)
        XCTAssertEqual(tab.localPath, local.path)

        tab.promptForNewDirectory(isLocal: false)
        var create = try XCTUnwrap(tab.fileNamePrompt)
        create.name = "项目 草稿"
        tab.applyFileNamePrompt(create)
        try await wait { tab.remoteItems.first?.name == create.name }
        tab.promptForRename(try XCTUnwrap(tab.remoteItems.first), isLocal: false)
        var rename = try XCTUnwrap(tab.fileNamePrompt)
        rename.name = "项目 定稿"
        tab.applyFileNamePrompt(rename)
        try await wait { tab.remoteItems.first?.name == rename.name }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remote.path), [rename.name])
        try await tab.delete(XCTUnwrap(tab.remoteItems.first), local: false, generation: tab.connectionGeneration)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: remote.path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: local.path).isEmpty)
        XCTAssertNil(tab.presentedError)
    }

    func testPublicMacLinkIsolatesLoginsAndHostTrustByPortAndRoundTripsBinaryFile() async throws {
        let (workspace, manager) = try makeWorkspace([], trusted: false)
        defer { workspace.disconnectAll() }
        let device = try MacLinkDevice(name: "书房", host: "Home.example.", publicSSHPort: 2222).validated()
        let other = try MacLinkDevice(name: "客厅", host: "home.example", publicSSHPort: 2223).validated()
        for mac in [other, device] {
            let presentation = ServerEditorPresentation(macName: mac.title, host: mac.host, publicSSHPort: mac.publicSSHPort)
            var draft = try XCTUnwrap(presentation.macDraft)
            draft.user = "alex"
            let credential = SSHCredential(id: draft.credentialID, serverID: draft.id, authentication: .agent)
            try manager.saveServer(draft, credential: credential, password: nil, adding: true)
        }
        let logins = device.logins(in: manager)
        XCTAssertEqual(logins.map(\.port), [2222])
        XCTAssertEqual(other.logins(in: manager).map(\.port), [2223])
        let server = try XCTUnwrap(logins.first)

        // The same fixture key has already been trusted for the other Mac on this domain.
        let otherKey = "[home.example]:2223 ssh-ed25519 fixture"
        try Data((otherKey + "\n").utf8).write(to: knownHosts)
        workspace.open(server, in: manager, directory: "~")
        let tab = workspace.active
        try await wait { tab.pendingTrust != nil }
        let trust = try XCTUnwrap(tab.pendingTrust)
        XCTAssertEqual(trust.host, "[home.example]:2222")
        XCTAssertFalse(trust.changed)
        XCTAssertEqual(trust.keyLine, "[home.example]:2222 ssh-ed25519 fixture")
        tab.trustAndConnect(trust, server: server, credential: manager.credential(for: server))
        try await wait { tab.connectionState == .connected && !tab.isRemoteLoading }
        let keys = try String(contentsOf: knownHosts, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(keys), [otherKey, trust.keyLine])

        let source = local.appending(path: "跨网 测试.bin")
        let payload = Data(UInt8.min...UInt8.max)
        try payload.write(to: source)
        tab.uploadURLs([source], to: tab.remotePath, generation: tab.connectionGeneration)
        try await wait { tab.remoteItems.first?.name == source.lastPathComponent }
        XCTAssertEqual(try Data(contentsOf: remote.appending(path: source.lastPathComponent)), payload)
        let downloads = local.appending(path: "下载")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: false)
        tab.navigateLocal(to: downloads.path)
        tab.download(tab.remoteItems)
        try await wait { workspace.transfers.transfers.count == 2 && workspace.transfers.transfers.allSatisfy { $0.state == .completed } }
        XCTAssertEqual(tab.localItems.first?.name, source.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: downloads.appending(path: source.lastPathComponent)), payload)
        XCTAssertNil(tab.presentedError)
    }

    func testSSHDirectoryUsesRemoteHomeAfterTrustAndOnTabReuse() async throws {
        let (workspace, manager) = try makeWorkspace([first], trusted: false)
        defer { workspace.disconnectAll() }
        let project = remote.appending(path: "项目 文件")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let tab = workspace.active
        workspace.open(first, in: manager, directory: "~")
        try await wait { tab.pendingTrust != nil }
        let trust = try XCTUnwrap(tab.pendingTrust)
        workspace.open(first, in: manager, directory: "~/项目 文件")
        tab.trustAndConnect(trust, server: first, credential: nil)
        try await wait { tab.connectionState == .connected && !tab.isRemoteLoading }
        XCTAssertNil(tab.presentedError)
        XCTAssertEqual(tab.sshDirectory?.home, remote.path)
        XCTAssertEqual(tab.remotePath, project.path)

        let generation = tab.connectionGeneration
        workspace.open(first, in: manager, directory: "~")
        try await wait { tab.remotePath == self.remote.path }
        workspace.open(first, in: manager, directory: "~/项目 文件")
        try await wait { tab.remotePath == project.path }
        XCTAssertEqual(tab.localPath, local.path)
        XCTAssertEqual(tab.connectionGeneration, generation)
        XCTAssertEqual(workspace.tabs.count, 1)
        tab.disconnect()
        XCTAssertNil(tab.sshDirectory)
    }

    func testSSHRequestForDisplayedDirectorySupersedesPendingNavigation() async throws {
        let (workspace, manager) = try makeWorkspace([first])
        defer { workspace.disconnectAll() }
        let project = remote.appending(path: "project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        workspace.open(first, in: manager)
        let tab = workspace.active
        try await wait { tab.remoteItems.count == 1 }
        tab.selectedRemoteIDs = [project.path]
        workspace.open(first, in: manager, directory: project.path)
        XCTAssertTrue(tab.isRemoteLoading)
        XCTAssertNil(tab.sshDirectory)
        workspace.open(first, in: manager, directory: "~")
        try await wait { !tab.isRemoteLoading }
        XCTAssertEqual(tab.remotePath, remote.path)
        XCTAssertEqual(tab.selectedRemoteIDs, [project.path])
        XCTAssertNil(tab.presentedError)
    }

    func testReturningFromSFTPFindsMatchingSplitOrStartsInDisplayedDirectory() async throws {
        let (workspace, servers) = try makeWorkspace([first, second])
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        let terminals = TerminalTestSupport.makeManager(preferences: TerminalPreferences(defaults: defaults), testCase: self)
        defer { workspace.disconnectAll(); terminals.sessions.forEach(terminals.close) }
        let project = remote.appending(path: "project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let session = terminals.openRemoteSession(server: first, credential: nil, jumpHost: nil)
        let target = session.activePane
        target.terminalView.startProcess(executable: "/bin/cat")
        target.terminalView.feed(text: "dev@host:~/project$ ")
        session.split(.vertical)
        let other = session.activePane
        other.terminalView.startProcess(executable: "/bin/cat")
        other.terminalView.feed(text: "dev@host:/opt$ echo unfinished")
        session.toggleMaximize(other.id)
        let wrongServer = terminals.openRemoteSession(server: second, credential: nil, jumpHost: nil)
        wrongServer.terminalView.startProcess(executable: "/bin/cat")
        wrongServer.terminalView.feed(text: "dev@host:~/project$ ")

        workspace.open(first, in: servers, directory: target.sftpDirectory)
        let tab = workspace.active
        try await wait { tab.remotePath == project.path }
        let current = try XCTUnwrap(tab.currentServer(in: servers))
        terminals.connect(to: current, using: servers, directory: try XCTUnwrap(tab.sshDirectory))
        XCTAssertTrue(terminals.selectedSession === session)
        XCTAssertTrue(session.activePane === target)
        XCTAssertNil(session.maximizedPaneID)
        XCTAssertEqual(terminals.sessions.count, 2)
        XCTAssertTrue(servers.history.isEmpty)

        await tab.navigateRemote(to: remote.path)
        terminals.connect(to: current, using: servers, directory: try XCTUnwrap(tab.sshDirectory))
        let newLogin = try XCTUnwrap(terminals.selectedSession)
        XCTAssertEqual(terminals.sessions.count, 3)
        XCTAssertEqual(newLogin.activePane.initialSSHDirectory, remote.path)
        XCTAssertEqual(terminals.sftpServer(for: newLogin, in: servers.servers), current)
        XCTAssertEqual(servers.history.map(\.serverID), [first.id])
        XCTAssertEqual(target.sftpDirectory, "~/project")
        XCTAssertEqual(other.sftpDirectory, "/opt")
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

    func testQuitChecksAreNonDestructiveUntilConfirmedAndNoNewTransfersStartAfterwards() async throws {
        let (workspace, manager) = try makeWorkspace([first])
        try Data("content".utf8).write(to: remote.appending(path: "file"))
        workspace.open(first, in: manager)
        let tab = workspace.active
        try await wait { tab.remoteItems.count == 1 }
        let queue = workspace.transfers
        let id = queue.enqueue(direction: .download, source: "file", destination: "local", totalBytes: 7,
                               connectionGeneration: tab.connectionGeneration, progressSize: { 0 }) { _ in
            try await Task.sleep(for: .seconds(15))
        }
        let warnings = await workspace.pendingOperations()
        XCTAssertEqual(warnings, ["1 项文件传输尚未完成。"])
        XCTAssertEqual(tab.connectionState, .connected)
        XCTAssertEqual(queue.transfers.first?.state, .transferring)
        await workspace.prepareForTermination()
        XCTAssertFalse(workspace.hasPendingShutdownWork)
        XCTAssertEqual(tab.connectionState, .disconnected)
        XCTAssertEqual(queue.transfers.first?.state, .cancelled)
        queue.enqueue(direction: .download, source: "late", destination: "late", totalBytes: 1, progressSize: { 0 }) { _ in XCTFail() }
        XCTAssertEqual(queue.transfers.map(\.id), [id])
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
        let warnings = await workspace.pendingOperations()
        XCTAssertTrue(warnings.isEmpty)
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
