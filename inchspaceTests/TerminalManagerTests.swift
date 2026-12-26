import XCTest
@testable import inchspace

@MainActor
final class TerminalManagerTests: XCTestCase {
    func testPinnedTabsDragAndRelativeSwitchFollowVisibleOrder() throws {
        let (preferences, suite) = makePreferences()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let tabs = (0..<4).map { _ in manager.openLocalSession(directory: "/tmp") }
        defer { tabs.forEach(manager.close) }
        tabs[1].isTabPinned = true
        tabs[2].isTabPinned = true
        let saved = [tabs[3].id, UUID(), tabs[1].id, tabs[1].id].map(\.uuidString).joined(separator: ",")
        let order = TerminalTabOrder(sessions: manager.sessions, saved: saved)
        XCTAssertEqual(order.ids, [tabs[1].id, tabs[2].id, tabs[3].id, tabs[0].id])
        XCTAssertEqual(order.relative(to: tabs[1].id, offset: -1), tabs[0].id)
        XCTAssertEqual(order.relative(to: tabs[0].id, offset: 1), tabs[1].id)
        let moved = try XCTUnwrap(order.moving(tabs[2].id, to: tabs[1].id))
        let reordered = TerminalTabOrder(sessions: manager.sessions, saved: moved)
        XCTAssertEqual(reordered.ids, [tabs[2].id, tabs[1].id, tabs[3].id, tabs[0].id])
        let clamped = try XCTUnwrap(reordered.moving(tabs[0].id, to: tabs[2].id))
        let result = TerminalTabOrder(sessions: manager.sessions, saved: clamped)
        XCTAssertEqual(result.ids, [tabs[2].id, tabs[1].id, tabs[0].id, tabs[3].id])
        XCTAssertFalse(tabs[0].isTabPinned)
        XCTAssertEqual(result.relative(to: tabs[1].id, offset: 1), tabs[0].id)
        XCTAssertNil(result.relative(to: UUID(), offset: 1))
        XCTAssertNil(result.moving(UUID(), to: tabs[1].id))
        tabs[2].isTabPinned = false
        XCTAssertEqual(TerminalTabOrder(sessions: manager.sessions, saved: clamped).ids.first, tabs[1].id)
        manager.close(tabs[1])
        XCTAssertEqual(TerminalTabOrder(sessions: manager.sessions, saved: clamped).ids, [tabs[2].id, tabs[0].id, tabs[3].id])
        XCTAssertEqual(manager.sessions.map(\.id), [tabs[0].id, tabs[2].id, tabs[3].id])
    }

    func testRenamingAndMarkingAnSSHSessionDoesNotChangeItsIdentityOrCloseTarget() throws {
        let (preferences, suite) = makePreferences()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let server = Server(name: "服务", host: "example.invalid", user: "test", credentialID: UUID())
        let session = manager.openRemoteSession(server: server, credential: nil, jumpHost: nil)
        let request = TerminalCloseRequest(session)
        session.renameTab("  生产环境  ")
        session.isTabPinned = true
        session.tabColor = .orange
        session.title = "终端自动更新的标题"
        XCTAssertEqual(session.tabTitle, "生产环境")
        XCTAssertTrue(session.tabDetails.contains(server.endpoint))
        XCTAssertTrue(session.tabDetails.contains("橙色标记"))
        XCTAssertEqual(manager.sftpServer(for: session, in: [server]), server)
        session.renameTab("  \n")
        XCTAssertEqual(session.tabTitle, session.title)
        let another = try XCTUnwrap(manager.duplicate(session))
        defer { manager.close(another) }
        XCTAssertEqual(another.tabColor, .none)
        XCTAssertFalse(another.isTabPinned)
        request.perform(in: manager)
        XCTAssertEqual(manager.sessions.map(\.id), [another.id])
        XCTAssertFalse(another.isRunning)
    }

    func testClosingPinnedOrMovedTabsFollowsVisibleNeighborsAndPreservesBackgroundSelection() {
        let (preferences, suite) = makePreferences()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let tabs = (0..<4).map { _ in manager.openLocalSession(directory: "/tmp") }
        defer { tabs.forEach(manager.close) }
        tabs[3].isTabPinned = true
        let saved = [tabs[1].id, tabs[2].id, tabs[0].id].map(\.uuidString).joined(separator: ",")
        func order() -> TerminalTabOrder { TerminalTabOrder(sessions: manager.sessions, saved: saved) }
        XCTAssertEqual(order().ids, [tabs[3].id, tabs[1].id, tabs[2].id, tabs[0].id])
        TerminalCloseRequest(tabs[3]).perform(in: manager, order: order())
        XCTAssertEqual(manager.selectedSessionID, tabs[1].id)
        TerminalCloseRequest(tabs[2]).perform(in: manager, order: order())
        XCTAssertEqual(manager.selectedSessionID, tabs[1].id)
        manager.select(tabs[0].id)
        TerminalCloseRequest(tabs[0]).perform(in: manager, order: order())
        XCTAssertEqual(manager.selectedSessionID, tabs[1].id)
        XCTAssertNil(order().neighbor(afterClosing: tabs[1].id))
    }

    func testPaneCloseApprovalKeepsItsOriginalTargetAndHonorsPreferences() {
        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        manager.aiSettings.terminalContextEnabled = true
        manager.aiSettings.recentOutputEnabled = true
        let session = manager.openLocalSession()
        defer { manager.close(session) }
        let first = session.activePane
        session.split(.vertical)
        let target = session.activePane
        target.terminalView.startProcess(executable: "/bin/cat")
        let request = TerminalCloseRequest(session, activePaneOnly: true)
        XCTAssertTrue(request.needsConfirmation(in: manager))
        preferences.confirmBeforeClosing = false
        XCTAssertFalse(request.needsConfirmation(in: manager))
        preferences.confirmBeforeClosing = true
        session.activate(first)
        XCTAssertFalse(TerminalCloseRequest(session, activePaneOnly: true).needsConfirmation(in: manager))
        XCTAssertTrue(TerminalCloseRequest(session).needsConfirmation(in: manager))
        XCTAssertEqual(session.panes.count, 2)
        request.perform(in: manager)
        request.perform(in: manager)
        XCTAssertEqual(session.panes.map(\.id), [first.id])
        XCTAssertTrue(manager.selectedSession === session)
    }

    func testDuplicateQuickConnectSessionPreservesUnsavedConfiguration() throws {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let server = Server(name: "临时会话", host: "example.test", user: "dev", port: 2022, credentialID: UUID())
        let session = manager.openRemoteSession(server: server, credential: nil, jumpHost: nil)
        let copy = try XCTUnwrap(manager.duplicate(session))
        XCTAssertNotEqual(copy.id, session.id)
        XCTAssertEqual(manager.sshCommand(for: session), manager.sshCommand(for: copy))
        XCTAssertTrue(manager.sshCommand(for: copy)?.contains("-p 2022") == true)
        XCTAssertEqual(manager.selectedSessionID, copy.id)
        XCTAssertFalse(copy.isRunning)
        manager.close(session)
        XCTAssertNil(manager.duplicate(session))
        XCTAssertNotNil(manager.sshCommand(for: copy))
    }

    func testDuplicateSSHSessionReportsPreparationFailure() throws {
        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        // The empty key path fails locally before launching SSH.
        let key = SSHCredential(serverID: UUID(), authentication: .sshKey)
        let server = Server(id: key.serverID, name: "Remote", host: "example.invalid", user: "test", credentialID: key.id)
        let session = manager.openRemoteSession(server: server, credential: key, jumpHost: nil)
        var failures = 0
        session.onSSHFailure = { failures += 1 }
        let copy = try XCTUnwrap(manager.duplicate(session))
        defer { manager.close(copy) }
        manager.close(session)
        copy.startIfNeeded()
        XCTAssertEqual(copy.connectionState, .error)
        XCTAssertEqual(failures, 1)
    }

    func testSFTPUsesOnlyTheCurrentSavedDirectServer() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let original = Server(name: "Remote", host: "example.test", user: "dev", credentialID: UUID())
        let session = manager.openRemoteSession(server: original, credential: nil, jumpHost: nil)
        XCTAssertNil(manager.sftpServer(for: session, in: []))
        var updated = original
        updated.name = "Renamed"
        updated.credentialID = UUID()
        XCTAssertEqual(manager.sftpServer(for: session, in: [updated]), updated)
        updated.port = 2222
        XCTAssertNil(manager.sftpServer(for: session, in: [updated]))
        updated = original
        updated.id = UUID()
        XCTAssertNil(manager.sftpServer(for: session, in: [updated]))
        updated = original
        updated.jumpHostID = UUID()
        XCTAssertNil(manager.sftpServer(for: session, in: [updated]))
        let viaJump = manager.openRemoteSession(server: updated, credential: nil, jumpHost: original)
        XCTAssertNil(manager.sftpServer(for: viaJump, in: [original]))
    }

    func testReturningFromSFTPPrefersSelectedThenNewestLiveSSHSession() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let server = Server(name: "Remote", host: "example.test", user: "dev", credentialID: UUID())
        let first = manager.openRemoteSession(server: server, credential: nil, jumpHost: nil)
        let second = manager.openRemoteSession(server: server, credential: nil, jumpHost: nil)
        defer { manager.close(first); manager.close(second) }
        XCTAssertNil(manager.runningSSHSession(for: server))
        // Attach local PTYs directly, without invoking the real SSH configuration provider.
        for tab in [first, second] { tab.terminalView.startProcess(executable: "/bin/cat") }
        XCTAssertEqual(manager.activeTaskCount, 2)
        manager.select(first.id)
        XCTAssertTrue(manager.runningSSHSession(for: server) === first)
        manager.openLocalSession()
        XCTAssertTrue(manager.runningSSHSession(for: server) === second)
        second.terminate()
        XCTAssertTrue(manager.runningSSHSession(for: server) === first)
        var changed = server
        changed.host = "updated.test"
        XCTAssertNil(manager.runningSSHSession(for: changed))
    }

    func testSFTPAndSSHRequireTheSameSavedJumpHostInBothDirections() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let jump = Server(name: "Gateway", host: "jump.test", user: "admin", credentialID: UUID())
        let target = Server(name: "Internal", host: "private.test", user: "dev", credentialID: UUID(), jumpHostID: jump.id)
        let session = manager.openRemoteSession(server: target, credential: nil, jumpHost: jump)
        defer { manager.close(session) }
        session.terminalView.startProcess(executable: "/bin/cat")

        var changed = jump
        changed.name = "Gateway renamed"
        XCTAssertEqual(manager.sftpServer(for: session, in: [target, changed]), target)
        XCTAssertTrue(manager.runningSSHSession(for: target, in: [target, changed]) === session)
        XCTAssertNil(manager.runningSSHSession(for: jump, in: [target, changed]))

        changed.port = 2222
        var nested = jump
        nested.jumpHostID = UUID()
        var direct = target
        direct.jumpHostID = nil
        for library in [[target], [target, changed], [target, nested], [direct, jump]] {
            XCTAssertNil(manager.sftpServer(for: session, in: library))
            XCTAssertNil(manager.runningSSHSession(for: target, in: library))
        }
        let incomplete = manager.openRemoteSession(server: target, credential: nil, jumpHost: nil)
        XCTAssertNil(manager.sftpServer(for: incomplete, in: [target, jump]))
    }

    func testLocalSessionsKeepIndependentIdentityAndSelection() {
        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)

        let first = manager.openLocalSession(directory: "/tmp")
        let second = manager.openLocalSession(directory: "/")

        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(manager.sessions.map(\.id), [first.id, second.id])
        XCTAssertEqual(manager.selectedSessionID, second.id)

        manager.select(first.id)
        XCTAssertEqual(manager.selectedSessionID, first.id)
        XCTAssertFalse(first.isRunning)
        XCTAssertFalse(second.isRunning)
    }

    func testSplitCreatesPaneInsideTheSelectedSessionWithoutAddingTab() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let primary = manager.openLocalSession(directory: "/tmp")

        manager.split(.horizontal)

        XCTAssertEqual(manager.selectedSessionID, primary.id)
        XCTAssertEqual(manager.sessions.count, 1)
        XCTAssertEqual(primary.panes.count, 2)
        XCTAssertNotEqual(primary.panes[0].id, primary.panes[1].id)
        XCTAssertEqual(
            primary.paneLayout,
            .split(.horizontal, .pane(primary.panes[0].id), .pane(primary.panes[1].id))
        )

        let secondaryID = primary.activePaneID
        XCTAssertTrue(primary.closePane(secondaryID))
        XCTAssertEqual(primary.panes.count, 1)
        XCTAssertEqual(manager.sessions.count, 1)
    }

    func testNestedSplitsAndPaneCloseKeepTheRemainingLayoutValid() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let session = manager.openLocalSession(directory: "/tmp")
        let firstID = session.activePaneID

        manager.split(.vertical)
        let secondID = session.activePaneID
        manager.split(.horizontal)
        let thirdID = session.activePaneID

        XCTAssertEqual(manager.sessions.count, 1)
        XCTAssertEqual(session.panes.count, 3)
        XCTAssertTrue(session.paneLayout.contains(firstID))
        XCTAssertTrue(session.paneLayout.contains(secondID))
        XCTAssertTrue(session.paneLayout.contains(thirdID))

        XCTAssertTrue(session.closePane(secondID))
        XCTAssertEqual(session.panes.count, 2)
        XCTAssertTrue(session.paneLayout.contains(firstID))
        XCTAssertFalse(session.paneLayout.contains(secondID))
        XCTAssertTrue(session.paneLayout.contains(thirdID))
        XCTAssertEqual(manager.sessions.count, 1)
    }

    func testServerConnectUsesUnifiedTerminalHandler() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-terminal-route-\(UUID().uuidString).json")
        let serverManager = ServerManager(persistence: ServerPersistence(fileURL: fileURL))
        let credential = SSHCredential(serverID: UUID(), authentication: .agent)
        let server = Server(name: "Remote", host: "10.0.0.8", user: "deploy", credentialID: credential.id)
        var routedServerID: UUID?
        serverManager.terminalConnectionHandler = { routedServerID = $0.id }

        serverManager.connect(to: server)

        XCTAssertEqual(routedServerID, server.id)
        try? FileManager.default.removeItem(at: fileURL)
    }

    func testSSHDirectoryIsScopedToTheReportingLogin() {
        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        preferences.startupDirectory = .last
        preferences.remember(directory: "/tmp")
        let session = makeSSHTestSession(preferences)
        defer { session.terminate() }

        let firstView = session.terminalView
        session.hostCurrentDirectoryUpdate(source: firstView, directory: "file://example.test/srv/Work%20Files")
        XCTAssertEqual(session.workingDirectory, "/srv/Work Files")
        XCTAssertEqual(preferences.workingDirectory, "/tmp")

        session.split(.vertical)
        let closed = session.activePane
        XCTAssertNil(closed.workingDirectory)
        XCTAssertTrue(session.closePane(closed.id))
        closed.startIfNeeded()
        closed.reconnect()
        XCTAssertFalse(closed.isRunning, "关闭后，延迟挂载不应再启动进程")
        XCTAssertEqual(session.workingDirectory, "/srv/Work Files")

        session.activePane.reconnect()
        firstView.dataReceived(slice: Array("late output".utf8)[...])
        session.hostCurrentDirectoryUpdate(source: firstView, directory: "/old")
        XCTAssertNil(session.workingDirectory)
        XCTAssertEqual(session.connectionState, .connecting)
        session.hostCurrentDirectoryUpdate(source: session.terminalView, directory: "/srv/project#1")
        XCTAssertEqual(session.workingDirectory, "/srv/project#1")
    }

    func testOnlyFailedSSHLoginRetriesAndKeepsSelectedPane() async throws {
        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        preferences.automaticallyReconnect = true
        let session = makeSSHTestSession(preferences)
        defer { session.terminate() }
        var failures = 0
        session.onSSHFailure = { failures += 1 }
        let normal = session.activePane
        let normalView = normal.terminalView
        normal.startIfNeeded()
        try session.insert(command: "0\r")
        for _ in 0..<40 where normal.connectionState != .disconnected {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(normal.connectionState, .disconnected)
        XCTAssertEqual(failures, 0)

        session.split(.vertical)
        let failed = session.activePane
        let failedView = failed.terminalView
        failed.startIfNeeded()
        try session.insert(command: "255\r")
        session.activate(normal)
        for _ in 0..<40 where failed.connectionState != .error {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(failed.lastError, "SSH 进程已退出（代码 255）。")
        XCTAssertEqual(failures, 1)
        for _ in 0..<100 where failed.terminalView === failedView {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(failed.terminalView === failedView)
        XCTAssertTrue(failed.isRunning)
        XCTAssertTrue(normal.terminalView === normalView)
        XCTAssertEqual(session.activePaneID, normal.id)
    }

    func testShellErrorsAndExplicitCloseDoNotReportSSHFailure() {
        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let remote = makeSSHTestSession(preferences)
        remote.onSSHFailure = { XCTFail("远程命令失败或主动关闭不代表 SSH 连接失败") }
        remote.startIfNeeded()
        remote.processTerminated(source: remote.terminalView, exitCode: 1 << 8)
        remote.terminate()
        remote.processTerminated(source: remote.terminalView, exitCode: 255)

        let local = TerminalSession(title: "Local", kind: .local(shell: "/bin/sh"), preferences: preferences) { _ in
            throw CocoaError(.fileReadNoPermission)
        }
        local.onSSHFailure = { XCTFail("本机进程失败应与 SSH 无关") }
        local.startIfNeeded()
        local.processTerminated(source: local.terminalView, exitCode: 255)
    }

    func testRemountRestoresOnlyActiveTerminalAndRespectsEditing() async {
        let (preferences, _) = makePreferences()
        let session = makeSSHTestSession(preferences)
        let first = session.activePane
        session.split(.vertical)
        let frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        let window = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let left = TerminalContainerView(frame: frame)
        let right = TerminalContainerView(frame: frame)
        let editor = NSTextView(frame: frame)
        window.contentView?.addSubview(left)
        window.contentView?.addSubview(right)
        window.contentView?.addSubview(editor)

        right.attach(session.terminalView)
        left.attach(first.terminalView)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertTrue(window.firstResponder === session.terminalView)

        right.detachTerminal()
        XCTAssertTrue(window.makeFirstResponder(editor))
        right.attach(session.terminalView)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertTrue(window.firstResponder === editor)
    }

    func testLocalPTYProcessesUnicodeANSIAndResize() async throws {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let session = manager.openLocalSession(directory: "/tmp")
        session.startIfNeeded()
        defer { session.terminate() }
        XCTAssertTrue(session.isRunning)

        session.terminalView.resize(cols: 100, rows: 30)
        XCTAssertEqual(session.terminalView.getTerminal().cols, 100)
        XCTAssertEqual(session.terminalView.getTerminal().rows, 30)

        try await Task.sleep(for: .milliseconds(300))
        let command = "printf '\\033[31mINCH%b\\033[0m\\n' 'SPACE_PTY_OK_\\u4f60\\u597d'; printf '8J+YgA==' | /usr/bin/base64 -D; printf '\\n'\r"
        let bytes = Array(command.utf8)
        session.terminalView.send(source: session.terminalView, data: bytes[...])
        var lastBuffer = ""
        for _ in 0..<40 {
            let data = session.terminalView.getTerminal().getBufferAsData()
            lastBuffer = String(decoding: data, as: UTF8.self)
            if lastBuffer.contains("INCHSPACE_PTY_OK_"), session.terminalView.findNext("😀") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(lastBuffer.contains("INCHSPACE_PTY_OK_"), "PTY 命令输出未进入 Cell Grid")
        XCTAssertTrue(lastBuffer.contains("你"), "缺少中文宽字符：\(lastBuffer.prefix(500))")
        XCTAssertTrue(lastBuffer.contains("好"), "缺少中文宽字符：\(lastBuffer.prefix(500))")
        XCTAssertTrue(session.terminalView.findNext("😀"), "SwiftTerm Grapheme Store 缺少 Emoji")
    }

    func testLocalShellPathPreservesPriorityAndLeavesLoginPathAlone() {
        let inherited = "/custom/node/bin:/usr/local/bin:/usr/bin:/opt/homebrew/bin:/bin"
        let clean = TerminalManager.localShellPath(inherited, cleanStartup: true)
        XCTAssertTrue(clean.hasPrefix(inherited))
        XCTAssertEqual(TerminalManager.localShellPath(clean, cleanStartup: true), clean)
        XCTAssertEqual(TerminalManager.localShellPath(inherited, cleanStartup: false), inherited)
    }

    func testLocalShellPathFallsBackForMissingOrEmptyPath() {
        let fallback = TerminalManager.localShellPath(nil, cleanStartup: true)
        XCTAssertEqual(TerminalManager.localShellPath("", cleanStartup: true), fallback)
        let entries = fallback.components(separatedBy: ":")
        XCTAssertFalse(entries.contains(""))
        XCTAssertTrue(entries.contains("/opt/homebrew/bin"))
        XCTAssertTrue(entries.contains("/usr/local/bin"))
        XCTAssertTrue(entries.contains("/usr/bin"))
    }

    func testCleanZshAddsHomebrewToMinimalAppPath() async throws {
        let store = AppEnvironmentStore.shared
        let previous = store.environment(merging: [:])
        defer { store.replaceOverrides(with: previous) }
        let inherited = "/usr/bin:/bin:/usr/sbin:/sbin:/custom/tools"
        store.replaceOverrides(with: ["PATH": inherited])

        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        preferences.shellOverride = "/bin/zsh"
        preferences.cleanShellStartup = true
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let session = manager.openLocalSession(directory: "/tmp")
        session.startIfNeeded()
        defer { session.terminate() }

        try session.insert(command: "printf '%s\\n' \"$PATH\"; printf 'PATH_%s\\n' DONE\r")
        for _ in 0..<60 {
            if session.recentOutput?.contains("PATH_DONE") == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let output = try XCTUnwrap(session.recentOutput)
        let path = try XCTUnwrap(output.split(whereSeparator: \.isNewline).first { $0.hasPrefix(inherited) })
        let entries = path.split(separator: ":")
        XCTAssertTrue(entries.contains("/opt/homebrew/bin"))
        XCTAssertTrue(entries.contains("/usr/local/bin"))
        XCTAssertEqual(entries.count, Set(entries).count)
    }

    func testNewLocalTerminalReceivesLatestManagedEnvironment() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "inchspace-terminal-env-\(UUID().uuidString)", directoryHint: .isDirectory)
        let home = root.appending(path: "home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer {
            AppEnvironmentStore.shared.replaceOverrides(with: [:])
            try? FileManager.default.removeItem(at: root)
        }
        let key = "INCHSPACE_TERMINAL_ENV_\(UUID().uuidString.replacingOccurrences(of: "-", with: "_"))"
        let value = "terminal-value-42"
        let toolsDirectory = root.appending(path: "tools", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: toolsDirectory, withIntermediateDirectories: true)
        let commandName = "inchspace-path-test-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        let executable = toolsDirectory.appending(path: commandName)
        try "#!/bin/sh\nprintf '__INCHSPACE_PATH_COMMAND__OK__END__\\n'\n"
            .write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let service = EnvironmentVariableService(homeDirectory: home)
        try service.createEnvironmentVariable(name: key, value: value)
        try service.createEnvironmentVariable(
            name: "INCHSPACE_TEST_TOOLS",
            value: toolsDirectory.path,
            exportToPath: true
        )

        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        preferences.cleanShellStartup = true
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let session = manager.openLocalSession(directory: "/tmp")
        session.startIfNeeded()
        defer { session.terminate() }

        try await Task.sleep(for: .milliseconds(250))
        let command = "printf '__INCHSPACE_ENV__%s__END__\\n' \"$\(key)\"; \(commandName)\r"
        session.terminalView.send(source: session.terminalView, data: Array(command.utf8)[...])
        var buffer = ""
        for _ in 0..<40 {
            buffer = String(decoding: session.terminalView.getTerminal().getBufferAsData(), as: UTF8.self)
            if buffer.contains("__INCHSPACE_ENV__\(value)__END__"),
               buffer.contains("__INCHSPACE_PATH_COMMAND__OK__END__") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(buffer.contains("__INCHSPACE_ENV__\(value)__END__"), "新终端未收到最新环境：\(buffer.prefix(500))")
        XCTAssertTrue(
            buffer.contains("__INCHSPACE_PATH_COMMAND__OK__END__"),
            "加入 PATH 后仍无法直接执行目录中的命令：\(buffer.prefix(500))"
        )
    }

    func testSourceEnvironmentFileAppliesToRunningLocalTerminal() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "inchspace-terminal-source-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appending(path: "profile with space")
        let key = "INCHSPACE_SOURCE_TEST"
        let value = "sourced-value-42"
        try "export \(key)='\(value)'\n".write(to: configURL, atomically: true, encoding: .utf8)

        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let session = manager.openLocalSession(directory: "/tmp")
        session.startIfNeeded()
        defer { session.terminate() }

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(manager.sourceEnvironmentFile(configURL))
        try await Task.sleep(for: .milliseconds(100))
        let command = "printf '__SOURCED__%s__END__\\n' \"$\(key)\"\r"
        session.terminalView.send(source: session.terminalView, data: Array(command.utf8)[...])
        var buffer = ""
        for _ in 0..<40 {
            buffer = String(decoding: session.terminalView.getTerminal().getBufferAsData(), as: UTF8.self)
            if buffer.contains("__SOURCED__\(value)__END__") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(buffer.contains("__SOURCED__\(value)__END__"), "source 未应用到运行中终端：\(buffer.prefix(500))")
    }

    func testTerminalContainerInsetsDefineTheRealGridArea() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let session = manager.openLocalSession(directory: "/tmp")
        let container = TerminalContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))

        container.attach(session.terminalView)
        container.layoutSubtreeIfNeeded()

        XCTAssertEqual(session.terminalView.frame, NSRect(x: 18, y: 14, width: 764, height: 472))
        let initialColumns = session.terminalView.getTerminal().cols
        let initialRows = session.terminalView.getTerminal().rows

        container.frame.size = NSSize(width: 600, height: 360)
        container.needsLayout = true
        container.layoutSubtreeIfNeeded()

        XCTAssertEqual(session.terminalView.frame, NSRect(x: 18, y: 14, width: 564, height: 332))
        XCTAssertLessThan(session.terminalView.getTerminal().cols, initialColumns)
        XCTAssertLessThan(session.terminalView.getTerminal().rows, initialRows)
    }

    func testTerminalContainerSurfaceTracksLiveThemeChanges() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let session = manager.openLocalSession(directory: "/tmp")
        let container = TerminalContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        container.attach(session.terminalView)

        for theme in [TerminalThemePreference.light, .oneDark, .inchspace, .light] {
            preferences.theme = theme
            session.applyAppearance()
            XCTAssertEqual(container.surfaceColor, session.terminalView.nativeBackgroundColor)
            XCTAssertEqual(container.layer?.backgroundColor, session.terminalView.nativeBackgroundColor.cgColor)
            XCTAssertTrue(container.isOpaque)
            XCTAssertTrue(session.terminalView.superview === container)
        }

        let replacement = TerminalContainerView(frame: container.frame)
        replacement.attach(session.terminalView)
        XCTAssertEqual(replacement.surfaceColor, session.terminalView.nativeBackgroundColor)
    }

    func testTerminalBackgroundDrawingDoesNotCoverAdjacentContent() throws {
        let container = TerminalContainerView(frame: NSRect(x: 0, y: 0, width: 80, height: 60))
        XCTAssertTrue(container.clipsToBounds)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 100, pixelsHigh: 100,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.red.setFill()
        NSRect(x: 0, y: 0, width: 100, height: 100).fill()
        container.updateSurfaceColor(.blue)
        container.draw(NSRect(x: 0, y: 0, width: 100, height: 100))
        context.flushGraphics()

        let outside = try XCTUnwrap(bitmap.colorAt(x: 90, y: 90)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(outside.redComponent, 1, accuracy: 0.01)
        XCTAssertEqual(outside.blueComponent, 0, accuracy: 0.01)
        let inside = try XCTUnwrap(bitmap.colorAt(x: 10, y: 50)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(inside.blueComponent, 1, accuracy: 0.01)
    }

    func testUnchangedTerminalLayoutDoesNotTriggerRepeatedGridResize() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let session = manager.openLocalSession(directory: "/tmp")
        let container = TerminalContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))

        container.attach(session.terminalView)
        container.layoutSubtreeIfNeeded()
        let updatesAfterInitialLayout = container.appliedTerminalFrameUpdates

        for _ in 0..<20 {
            container.attach(session.terminalView)
            container.needsLayout = true
            container.layoutSubtreeIfNeeded()
        }

        XCTAssertGreaterThan(updatesAfterInitialLayout, 0)
        XCTAssertEqual(
            container.appliedTerminalFrameUpdates,
            updatesAfterInitialLayout,
            "侧栏状态刷新但终端可用区域未变化时，不应反复触发 SwiftTerm 网格 resize"
        )
    }

    func testMovingPrimaryTerminalToSplitContainerSurvivesOldContainerTeardown() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let primary = manager.openLocalSession(directory: "/tmp")
        let originalContainer = TerminalContainerView(
            frame: NSRect(x: 0, y: 0, width: 900, height: 500)
        )
        let leftSplitContainer = TerminalContainerView(
            frame: NSRect(x: 0, y: 0, width: 450, height: 500)
        )

        originalContainer.attach(primary.terminalView)
        leftSplitContainer.attach(primary.terminalView)
        originalContainer.detachTerminal()

        XCTAssertTrue(primary.terminalView.superview === leftSplitContainer)
        XCTAssertEqual(
            primary.terminalView.frame,
            NSRect(x: 18, y: 14, width: 414, height: 472)
        )

        originalContainer.frame.size = NSSize(width: 300, height: 200)
        originalContainer.needsLayout = true
        originalContainer.layoutSubtreeIfNeeded()

        XCTAssertEqual(
            primary.terminalView.frame,
            NSRect(x: 18, y: 14, width: 414, height: 472),
            "旧容器不应再移除或调整已经迁移到左侧分屏的当前终端"
        )
    }

    func testRepeatedSplitLayoutChangesCannotLetStaleContainersStealTerminals() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let primary = manager.openLocalSession(directory: "/tmp")
        manager.split(.vertical)
        let secondary = primary.activePane
        let firstPane = primary.panes[0]

        var previousPrimary = TerminalContainerView(
            frame: NSRect(x: 0, y: 0, width: 450, height: 500)
        )
        var previousSecondary = TerminalContainerView(
            frame: NSRect(x: 450, y: 0, width: 450, height: 500)
        )
        previousPrimary.attach(firstPane.terminalView)
        previousSecondary.attach(secondary.terminalView)

        for iteration in 0..<30 {
            let isVertical = iteration.isMultiple(of: 2)
            let paneSize = isVertical
                ? NSSize(width: 450, height: 500)
                : NSSize(width: 900, height: 250)
            let currentPrimary = TerminalContainerView(
                frame: NSRect(origin: .zero, size: paneSize)
            )
            let currentSecondary = TerminalContainerView(
                frame: NSRect(origin: .zero, size: paneSize)
            )

            currentPrimary.attach(firstPane.terminalView)
            currentSecondary.attach(secondary.terminalView)

            // Simulate late update/dismantle callbacks from the hierarchy that
            // SwiftUI just replaced while changing split orientation.
            previousPrimary.attach(firstPane.terminalView)
            previousSecondary.attach(secondary.terminalView)
            previousPrimary.detachTerminal()
            previousSecondary.detachTerminal()

            XCTAssertTrue(firstPane.terminalView.superview === currentPrimary)
            XCTAssertTrue(secondary.terminalView.superview === currentSecondary)
            XCTAssertGreaterThan(firstPane.terminalView.frame.width, 0)
            XCTAssertGreaterThan(secondary.terminalView.frame.height, 0)

            previousPrimary = currentPrimary
            previousSecondary = currentSecondary
        }
    }

    func testLightDarkAndSystemThemesResolveDistinctSurfaces() {
        let (preferences, _) = makePreferences()
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let session = manager.openLocalSession(directory: "/tmp")

        preferences.theme = .light
        session.applyAppearance()
        let lightBackground = session.terminalView.nativeBackgroundColor

        preferences.theme = .dark
        session.applyAppearance()
        let darkBackground = session.terminalView.nativeBackgroundColor

        XCTAssertNotEqual(lightBackground, darkBackground)

        preferences.theme = .system
        session.applyAppearance(systemIsDark: false)
        let systemLightBackground = session.terminalView.nativeBackgroundColor
        session.applyAppearance(systemIsDark: true)
        let systemDarkBackground = session.terminalView.nativeBackgroundColor

        XCTAssertEqual(systemLightBackground, lightBackground)
        XCTAssertEqual(systemDarkBackground, darkBackground)
    }

    func testTerminalDefaultsToIndependentDarkWorkspace() {
        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(preferences.theme, .inchspace)
        XCTAssertEqual(preferences.promptStyle, .contextual)
        XCTAssertEqual(preferences.lineHeight, 1.20)
    }

    func testSavedMacOSDarkThemeIsNotOverwritten() {
        let suiteName = "inchspace-tests-terminal-migration-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(TerminalThemePreference.macOSDark.rawValue, forKey: "terminal.preferences.theme")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = TerminalPreferences(defaults: defaults)

        XCTAssertEqual(preferences.theme, .macOSDark)
        XCTAssertEqual(defaults.string(forKey: "terminal.preferences.theme"), TerminalThemePreference.macOSDark.rawValue)
    }

    func testMigrationPreservesAnExplicitNamedTerminalTheme() {
        let suiteName = "inchspace-tests-terminal-migration-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(TerminalThemePreference.dracula.rawValue, forKey: "terminal.preferences.theme")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = TerminalPreferences(defaults: defaults)

        XCTAssertEqual(preferences.theme, .dracula)
    }

    func testSavedAppearancePreferencesRemainUnchanged() {
        let suiteName = "inchspace-tests-saved-appearance-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("system", forKey: "terminal.preferences.theme")
        defaults.set("compactPath", forKey: "terminal.preferences.promptStyle")
        defaults.set(1.12, forKey: "terminal.preferences.lineHeight")
        defaults.set(16.0, forKey: "terminal.preferences.fontSize")
        let preferences = TerminalPreferences(defaults: defaults)
        XCTAssertEqual(preferences.theme, .system)
        XCTAssertEqual(preferences.promptStyle, .compactPath)
        XCTAssertEqual(preferences.lineHeight, 1.12)
        XCTAssertEqual(preferences.fontSize, 16)
    }

    func testRecommendedAppearancePreservesFontAndCustomPrompt() {
        let (preferences, _) = makePreferences()
        preferences.fontSize = 17
        preferences.customPrompt = "my prompt "
        preferences.applyRecommendedAppearance()
        XCTAssertEqual(preferences.theme, .inchspace)
        XCTAssertEqual(preferences.promptStyle, .contextual)
        XCTAssertEqual(preferences.fontSize, 17)
        XCTAssertEqual(preferences.customPrompt, "my prompt ")
        let appearance = TerminalAppearance(theme: .inchspace, resolvedDark: false, preferences: preferences)
        XCTAssertEqual(appearance.ansiPalette.count, 16)
        let dark = TerminalAppearance(theme: .inchspace, resolvedDark: true, preferences: preferences)
        XCTAssertEqual(appearance.background, dark.background)
    }

    func testContextualPromptUsesShellSpecificEscapes() {
        let (preferences, _) = makePreferences()
        preferences.promptStyle = .contextual
        let zsh = TerminalManager.prompt(for: "zsh", preferences: preferences)
        XCTAssertTrue(zsh.contains("%~"))
        XCTAssertTrue(zsh.contains("\n"))
        XCTAssertTrue(zsh.contains("%(?."))
        let bash = TerminalManager.prompt(for: "bash", preferences: preferences)
        XCTAssertTrue(bash.contains("\\w"))
        XCTAssertTrue(bash.contains("$?"))
        XCTAssertFalse(bash.contains("%F"))
        XCTAssertEqual(TerminalManager.prompt(for: "fish", preferences: preferences), "$ ")
        preferences.promptStyle = .custom
        preferences.customPrompt = "unchanged> "
        XCTAssertEqual(TerminalManager.prompt(for: "zsh", preferences: preferences), "unchanged> ")
    }

    func testTerminalContextPreservesSplitUTF8AndUsesBoundedCompleteLines() {
        var buffer = TerminalOutputBuffer()
        let utf8 = Array("中文📝".utf8)
        for byte in utf8 { buffer.append([byte][...]) }
        XCTAssertEqual(buffer.text, "中文📝")
        buffer.append(Array(String(repeating: "资", count: 30_000).utf8)[...])
        XCTAssertLessThanOrEqual(buffer.text.utf8.count, 64 * 1024)
        XCTAssertFalse(buffer.text.contains("�"))
        buffer.append(Array("\n最后一行\n".utf8)[...])
        XCTAssertEqual(buffer.text, "最后一行\n")
    }

    func testCopilotRedactsCommandSelectionAndColoredTerminalOutput() async throws {
        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        manager.aiSettings.terminalContextEnabled = true
        manager.aiSettings.recentOutputEnabled = true
        let session = manager.openLocalSession()
        defer { manager.close(session) }
        session.terminalView.startProcess(executable: "/bin/cat")
        try session.run(command: "token='demo value'") { _ in }
        session.terminalView.dataReceived(slice: Array("\u{1b}[31mpassword:\u{1b}[0m sample\n".utf8)[...])
        let context = await manager.aiCopilot.contextBuilder?(session.id, "KEY=selected")
        XCTAssertEqual(context?.lastCommand, "token='****'")
        XCTAssertEqual(context?.selectedText, "KEY=****")
        XCTAssertTrue(context?.recentOutput?.contains("password: ****") == true)
        XCTAssertEqual(session.lastAICommand, "token='demo value'")
    }

    func testAICommandRoutesBySessionIDInsteadOfSelectedTab() async throws {
        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let target = manager.openLocalSession(directory: "/tmp")
        let selected = manager.openLocalSession(directory: "/tmp")
        target.startIfNeeded()
        selected.startIfNeeded()
        defer { target.terminate(); selected.terminate() }
        try await Task.sleep(for: .milliseconds(200))

        manager.aiCopilot.runApproved("printf '__AI_SESSION_ROUTE_OK__\\n'", sessionID: target.id)

        var targetBuffer = ""
        var selectedBuffer = ""
        for _ in 0..<40 {
            targetBuffer = String(decoding: target.terminalView.getTerminal().getBufferAsData(), as: UTF8.self)
            selectedBuffer = String(decoding: selected.terminalView.getTerminal().getBufferAsData(), as: UTF8.self)
            if targetBuffer.contains("__AI_SESSION_ROUTE_OK__") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(manager.selectedSessionID, selected.id)
        XCTAssertTrue(targetBuffer.contains("__AI_SESSION_ROUTE_OK__"))
        XCTAssertFalse(selectedBuffer.contains("__AI_SESSION_ROUTE_OK__"), "AI command leaked into the selected tab")
    }

    func testRemoteKindUsesItsExistingPTYForAICommandAndReturnsExitCode() async throws {
        let (preferences, suiteName) = makePreferences()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let session = TerminalSession(
            title: "Mock SSH",
            kind: .ssh(serverID: UUID(), endpoint: "root@example.test"),
            preferences: preferences
        ) { _ in
            TerminalProcessConfiguration(
                executable: "/bin/zsh",
                arguments: ["-f"],
                environment: nil,
                execName: "ssh-test-transport",
                currentDirectory: "/tmp",
                resource: nil
            )
        }
        session.startIfNeeded()
        defer { session.terminate() }
        try await Task.sleep(for: .milliseconds(150))
        let completed = expectation(description: "PTY exit marker")
        var receivedExitCode: Int?

        try session.run(command: "printf '__REMOTE_PTY_ROUTE_OK__\\n'; false") { result in
            receivedExitCode = try? result.get()
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)

        let buffer = String(decoding: session.terminalView.getTerminal().getBufferAsData(), as: UTF8.self)
        XCTAssertTrue(buffer.contains("__REMOTE_PTY_ROUTE_OK__"))
        XCTAssertEqual(receivedExitCode, 1)
        XCTAssertTrue(session.kind.isRemote)
    }

    private func makeSSHTestSession(_ preferences: TerminalPreferences) -> TerminalSession {
        // Exercise the real PTY and exit callbacks with a local process controlled by the test.
        TerminalSession(title: "Mock SSH", kind: .ssh(serverID: UUID(), endpoint: "dev@example.test"),
                        preferences: preferences) { _ in
            TerminalProcessConfiguration(executable: "/bin/sh", arguments: ["-c", "read code; exit \"$code\""],
                                         environment: nil, execName: "sh", currentDirectory: "/tmp", resource: nil)
        }
    }

    private func makePreferences() -> (TerminalPreferences, String) {
        let suiteName = "inchspace-tests-terminal-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (TerminalPreferences(defaults: defaults), suiteName)
    }
}
