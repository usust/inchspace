import XCTest
@testable import inchspace

@MainActor
final class SSHWorkingDirectoryTests: XCTestCase {
    private func makeSession() -> TerminalSession {
        let suite = "SSHWorkingDirectoryTests.\(UUID().uuidString)"
        let preferences = TerminalPreferences(defaults: UserDefaults(suiteName: suite)!)
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let manager = TerminalTestSupport.makeManager(preferences: preferences, testCase: self)
        let server = Server(name: "Remote", host: "example.invalid", user: "root", credentialID: UUID())
        // Feed the emulator directly without mounting a canvas or starting SSH.
        return manager.openRemoteSession(server: server, credential: nil, jumpHost: nil)
    }

    func testFollowsCurrentBashPromptAfterDirectoryChanges() {
        let session = makeSession()
        let view = session.terminalView
        view.feed(text: "root@hb:/opt/deploy# ")
        XCTAssertEqual(session.activePane.sftpDirectory, "/opt/deploy")
        view.feed(text: "cd zhao/\r\nroot@hb:/opt/deploy/zhao# ls\r\nconfig.yaml  log\r\nroot@hb:/opt/deploy/zhao# ")
        XCTAssertEqual(session.activePane.sftpDirectory, "/opt/deploy/zhao")
        view.feed(text: "cd /missing\r\nbash: cd: /missing: No such file or directory\r\nroot@hb:/opt/deploy/zhao# ")
        XCTAssertEqual(session.activePane.sftpDirectory, "/opt/deploy/zhao")
        XCTAssertNil(session.workingDirectory)
    }

    func testReassemblesWrappedColoredPromptWithWideCharacters() {
        let session = makeSession()
        let view = session.terminalView
        view.resize(cols: 24, rows: 5)
        view.feed(text: "\u{1B}[32mroot@hb\u{1B}[0m:\u{1B}[34m/opt/deploy/")
        view.feed(text: "项目 文件/版本#1\u{1B}[0m# ")
        XCTAssertEqual(session.activePane.sftpDirectory, "/opt/deploy/项目 文件/版本#1")
    }

    func testKeepsPromptCharactersInPathsAndIgnoresUnsubmittedCD() {
        let session = makeSession()
        session.terminalView.feed(text: "(venv) root@hb:/opt/100% done/# files# ")
        XCTAssertEqual(session.activePane.sftpDirectory, "/opt/100% done/# files")
        session.terminalView.feed(text: "\r\nroot@hb:/opt/deploy# cd zhao/")
        XCTAssertEqual(session.activePane.sftpDirectory, "/opt/deploy")
    }

    func testOSC7TakesPriorityOverPromptAndPromptOverTitle() {
        let session = makeSession()
        let view = session.terminalView
        view.feed(text: "\u{1B}]0;root@hb: /srv/from title\u{7}")
        XCTAssertEqual(session.activePane.sftpDirectory, "/srv/from title")
        view.feed(text: "\u{1B}]2;root@hb: ~/work\u{7}")
        XCTAssertEqual(session.activePane.sftpDirectory, "~/work")
        XCTAssertEqual(session.title, "Remote")
        view.feed(text: "root@hb /srv/prompt % ")
        XCTAssertEqual(session.activePane.sftpDirectory, "/srv/prompt")
        view.feed(text: "\u{1B}]7;file://hb/srv/Work%20Files\u{7}")
        XCTAssertEqual(session.activePane.sftpDirectory, "/srv/Work Files")
    }

    func testEachPaneKeepsItsOwnPromptAndUsesTheRemoteHome() throws {
        let session = makeSession()
        let first = session.activePane
        first.terminalView.feed(text: "root@hb:~# ")
        session.split(.vertical)
        XCTAssertNil(session.activePane.sftpDirectory)
        session.terminalView.feed(text: "[root@hb ~/项目 文件]# ")
        let directory = try XCTUnwrap(session.activePane.sftpDirectory)
        XCTAssertEqual(directory, "~/项目 文件")
        XCTAssertEqual(SSHWorkingDirectory.resolve(directory, home: "/root"), "/root/项目 文件")
        XCTAssertEqual(SSHWorkingDirectory.resolve(directory, home: "/"), "/项目 文件")
        session.activate(first)
        XCTAssertEqual(session.activePane.sftpDirectory, "~")
    }

    func testScrollingIntoHistoryDoesNotChangeTheLiveDirectoryOrScrollPosition() {
        let session = makeSession()
        let view = session.terminalView
        view.resize(cols: 48, rows: 4)
        view.feed(text: String(repeating: "root@hb:/old# \r\n", count: 12) + "root@hb:/current# ")
        XCTAssertTrue(view.canScroll)
        view.scroll(toPosition: 0)
        XCTAssertEqual(session.activePane.sftpDirectory, "/current")
        XCTAssertEqual(view.scrollPosition, 0)
    }

    func testIgnoresOrdinaryOutputAmbiguousBasenamesAndAlternateScreen() {
        let session = makeSession()
        let view = session.terminalView
        view.feed(text: "\u{1B}]2;vim /etc/hosts\u{7}root@hb:/previous# cat log\r\noutput: /srv/files")
        XCTAssertNil(session.activePane.sftpDirectory)
        view.feed(text: "\r\n[root@hb deploy]# ")
        XCTAssertNil(session.activePane.sftpDirectory)
        view.feed(text: "\u{1B}[?1049h\u{1B}[Hroot@hb:/editor# ")
        XCTAssertTrue(view.getTerminal().isCurrentBufferAlternate)
        XCTAssertNil(session.activePane.sftpDirectory)
    }

    func testReturningToDirectorySkipsAnEditorUsingTheAlternateScreen() {
        let session = makeSession()
        defer { session.terminate() }
        let view = session.terminalView
        view.startProcess(executable: "/bin/cat")
        view.feed(text: "\u{1B}]7;file://hb/opt/project\u{7}\u{1B}[?1049h")
        let directory = SSHWorkingDirectory(path: "/opt/project", home: "/root")
        XCTAssertNil(session.runningPane(in: directory))
        view.feed(text: "\u{1B}[?1049l")
        XCTAssertTrue(session.runningPane(in: directory) === session.activePane)
    }

    func testDirectoryLoginQuotesThePathAndLaunchesTheShellThere() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "项目 O'Brien \"v2\" $HOME $(pwd) ; #1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shell = root.appending(path: "test shell")
        try Data("#!/bin/sh\nprintf '%s\\n%s' \"$1\" \"$PWD\"\n".utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        let jump = Server(name: "Jump", host: "jump.invalid", user: "guest", credentialID: UUID())
        let server = Server(name: "Remote", host: "hb.invalid", user: "root", credentialID: UUID(), jumpHostID: jump.id)
        let plain = try SSHConnectionManager.configuration(server: server, credential: nil, jumpHost: jump)
        let launch = try SSHConnectionManager.configuration(server: server, credential: nil, jumpHost: jump, directory: folder.path)
        XCTAssertEqual(plain.arguments.last, "root@hb.invalid")
        XCTAssertFalse(plain.arguments.contains("-t"))
        XCTAssertTrue(plain.arguments.contains("-J"))
        XCTAssertEqual(Array(launch.arguments.dropLast()), ["-t"] + plain.arguments)
        XCTAssertEqual(launch.currentDirectory, plain.currentDirectory)

        // Exercise the actual remote command against a local stand-in shell, without SSH.
        let command = try XCTUnwrap(launch.arguments.last)
        let result = try await OpenSSHProcess.run(executable: "/bin/sh", arguments: ["-c", command],
                                                  environment: ["SHELL": shell.path])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "-l\n" + folder.path)
        for path in ["", "~/project", "../project", "/srv/a\nb", "/bad\0path"] {
            XCTAssertThrowsError(try SSHConnectionManager.configuration(server: server, credential: nil, jumpHost: jump,
                                                                         directory: path))
        }
    }

    func testExplicitSSHDirectoryIsIndependentOfLocalInheritanceAndSplits() {
        let suite = "SSHWorkingDirectoryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = TerminalPreferences(defaults: defaults)
        preferences.inheritWorkingDirectory = false
        var requested: [String?] = []
        let session = TerminalSession(title: "Remote", kind: .ssh(serverID: UUID(), endpoint: "root@hb"),
                                      preferences: preferences, initialSSHDirectory: "/opt/deploy") { directory in
            requested.append(directory)
            throw CocoaError(.fileNoSuchFile)
        }
        defer { session.terminate() }
        session.startIfNeeded()
        session.activePane.reconnect()
        session.split(.vertical)
        session.startIfNeeded()
        XCTAssertEqual(requested, ["/opt/deploy", "/opt/deploy", nil])
    }
}
