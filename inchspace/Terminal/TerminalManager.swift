import Combine
import Foundation
import SwiftTerm

/// Keep the original target even if focus moves while the alert is open.
@MainActor
struct TerminalCloseRequest {
    let session: TerminalSession
    let paneID: UUID?

    init(_ session: TerminalSession, activePaneOnly: Bool = false) {
        self.session = session
        paneID = activePaneOnly && session.panes.count > 1 ? session.activePaneID : nil
    }

    func needsConfirmation(in manager: TerminalManager) -> Bool {
        guard manager.preferences.confirmBeforeClosing else { return false }
        if let paneID { return session.pane(id: paneID)?.isRunning == true }
        return session.isRunning
    }

    func perform(in manager: TerminalManager, order: TerminalTabOrder? = nil) {
        guard manager.session(id: session.id) === session else { return }
        if let paneID { session.closePane(paneID) }
        else { manager.close(session, preferring: order?.neighbor(afterClosing: session.id)) }
    }
}

@MainActor
final class TerminalManager: ObservableObject {
    @Published private(set) var sessions: [TerminalSession] = []
    @Published var selectedSessionID: UUID?

    let preferences: TerminalPreferences
    let aiSettings: TerminalAISettings
    let aiCopilot: TerminalAICopilotController
    private enum LaunchConfiguration {
        case local(directory: String, shell: String, python: PythonEnvironment?)
        case ssh(Server, SSHCredential?, jumpHost: Server?)
    }
    private var launchConfigurations: [UUID: LaunchConfiguration] = [:]
    private var sessionObservers: [UUID: AnyCancellable] = [:]

    init(preferences: TerminalPreferences? = nil, aiSettings: TerminalAISettings? = nil) {
        self.preferences = preferences ?? TerminalPreferences()
        let aiSettings = aiSettings ?? TerminalAISettings()
        self.aiSettings = aiSettings
        self.aiCopilot = TerminalAICopilotController(settings: aiSettings)
        aiCopilot.contextBuilder = { [weak self] sessionID, selection in
            guard let self else { return nil }
            return await self.buildAIContext(sessionID: sessionID, selection: selection)
        }
        aiCopilot.insertHandler = { [weak self] command, sessionID in
            guard let session = self?.session(id: sessionID) else { throw TerminalAIError.sessionUnavailable }
            try session.insert(command: command)
        }
        aiCopilot.runHandler = { [weak self] command, sessionID, completion in
            guard let session = self?.session(id: sessionID) else { throw TerminalAIError.sessionUnavailable }
            try session.run(command: command, completion: completion)
        }
        aiCopilot.interruptHandler = { [weak self] sessionID in
            self?.session(id: sessionID)?.interruptActiveCommand()
        }
    }

    var selectedSession: TerminalSession? {
        session(id: selectedSessionID)
    }

    @discardableResult
    func openLocalSession(directory: String? = nil) -> TerminalSession {
        makeLocalSession(directory: directory, selects: true)
    }

    @discardableResult
    func openPythonSession(_ environment: PythonEnvironment, scriptCommand: String? = nil) throws -> TerminalSession {
        try PythonEnvironmentService.validate(environment)
        _ = try PythonEnvironmentService.activationCommand(for: environment, shell: preferences.resolvedShell)
        return makeLocalSession(directory: environment.workingDirectory, selects: true,
                                pythonEnvironment: environment, scriptCommand: scriptCommand)
    }

    /// SFTP may return to an existing shell only when it already has the requested directory.
    func connect(to server: Server, using manager: ServerManager, directory: SSHWorkingDirectory? = nil) {
        if let directory, let session = runningSSHSession(for: server, in: manager.servers, directory: directory),
           let pane = session.runningPane(in: directory) {
            session.onReviewPane?(pane.id)
            return
        }
        let jumpHost = server.jumpHostID.flatMap { id in manager.servers.first { $0.id == id } }
        let reportFailure = manager.terminalFailureHandler(for: server)
        guard server.jumpHostID == nil || jumpHost != nil else {
            reportFailure?()
            manager.presentedError = ServerPresentedError("找不到指定的跳板机，请检查服务器配置。")
            return
        }
        let session = openRemoteSession(server: server, credential: manager.credential(for: server),
                                        jumpHost: jumpHost, directory: directory?.path)
        session.onSSHFailure = reportFailure
        manager.recordTerminalConnection(server)
    }

    @discardableResult
    func openRemoteSession(
        server: Server,
        credential: SSHCredential?,
        jumpHost: Server?,
        directory: String? = nil
    ) -> TerminalSession {
        let session = TerminalSession(
            title: server.name,
            kind: .ssh(serverID: server.id, endpoint: server.endpoint),
            preferences: preferences,
            initialSSHDirectory: directory
        ) { initialDirectory in
            try SSHConnectionManager.configuration(
                server: server,
                credential: credential,
                jumpHost: jumpHost,
                directory: initialDirectory
            )
        }
        launchConfigurations[session.id] = .ssh(server, credential, jumpHost: jumpHost)
        sessions.append(session)
        observe(session)
        configureAI(for: session)
        selectedSessionID = session.id
        return session
    }

    func sshCommand(for session: TerminalSession) -> String? {
        guard case let .ssh(server, credential, jump)? = launchConfigurations[session.id] else { return nil }
        return ServerManager.sshCommand(server: server, credential: credential, jumpHost: jump)
    }

    func sftpServer(for session: TerminalSession, in servers: [Server]) -> Server? {
        guard case let .ssh(server, _, jump)? = launchConfigurations[session.id],
              let saved = server.savedConnection(in: servers), saved.jumpHostID == jump?.id else { return nil }
        // A saved jump host may have been edited or removed while this shell was open.
        if let jump {
            guard jump.id != saved.id, jump.jumpHostID == nil, jump.savedConnection(in: servers) != nil else { return nil }
        }
        return saved
    }

    /// Reuse the selected login first, then the newest matching tab with a live pane.
    func runningSSHSession(for server: Server, in servers: [Server]? = nil,
                           directory: SSHWorkingDirectory? = nil) -> TerminalSession? {
        let saved = servers ?? [server]
        guard server.savedConnection(in: saved) != nil else { return nil }
        func matches(_ session: TerminalSession) -> Bool {
            sftpServer(for: session, in: saved)?.id == server.id && session.runningPane(in: directory) != nil
        }
        if let selectedSession, matches(selectedSession) { return selectedSession }
        return sessions.last(where: matches)
    }

    @discardableResult func duplicate(_ session: TerminalSession) -> TerminalSession? {
        switch launchConfigurations[session.id] {
        case let .ssh(server, credential, jump):
            let copy = openRemoteSession(server: server, credential: credential, jumpHost: jump)
            copy.onSSHFailure = session.onSSHFailure
            return copy
        case let .local(directory, shell, python):
            return makeLocalSession(directory: session.workingDirectory ?? directory, selects: true, pythonEnvironment: python, requestedShell: shell)
        case nil: return nil
        }
    }

    func select(_ id: UUID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        selectedSessionID = id
        selectedSession?.focus()
    }

    func close(_ session: TerminalSession) {
        close(session, preferring: nil)
    }

    fileprivate func close(_ session: TerminalSession, preferring neighbor: UUID?) {
        guard let index = sessions.firstIndex(where: { $0.id == session.id }) else { return }
        session.terminate()
        sessions.remove(at: index)
        aiCopilot.removeConversation(for: session.id)
        sessionObservers[session.id] = nil
        launchConfigurations[session.id] = nil
        if selectedSessionID == session.id {
            if let neighbor, sessions.contains(where: { $0.id == neighbor }) { selectedSessionID = neighbor }
            else { selectedSessionID = sessions.indices.contains(index) ? sessions[index].id : sessions.last?.id }
        }
    }

    func split(_ orientation: TerminalSplitOrientation) {
        guard let session = selectedSession else {
            _ = openLocalSession()
            return
        }
        session.split(orientation)
    }

    var activeTaskCount: Int {
        sessions.reduce(0) { count, session in
            count + session.panes.count { $0.isRunning && (session.kind.isRemote || $0.hasForegroundJob) }
        }
    }

    func reconnectSelected() {
        selectedSession?.activePane.reconnect()
    }

    func applyPreferences() {
        sessions.forEach { $0.applyAppearance() }
    }

    /// Reloads a user Shell configuration in the currently active local terminal.
    /// Running remote sessions are intentionally excluded because the URL belongs to this Mac.
    @discardableResult
    func sourceEnvironmentFile(_ url: URL) -> Bool {
        guard let session = selectedSession,
              case .local = session.kind,
              session.activePane.isRunning else { return false }
        let quotedPath = FileSyncTask.shellQuote(url.path)
        let command = "source \(quotedPath)\r"
        let bytes = Array(command.utf8)
        session.activePane.terminalView.send(source: session.activePane.terminalView, data: bytes[...])
        return true
    }

    func session(id: UUID?) -> TerminalSession? {
        guard let id else { return nil }
        return sessions.first { $0.id == id }
    }

    private func makeLocalSession(
        directory: String?, selects: Bool,
        pythonEnvironment: PythonEnvironment? = nil, scriptCommand: String? = nil, requestedShell: String? = nil
    ) -> TerminalSession {
        let shell = requestedShell ?? preferences.resolvedShell
        let shellName = URL(fileURLWithPath: shell).lastPathComponent
        let resolvedDirectory = directory ?? preferences.workingDirectory
        let sessionPreferences = preferences
        var initialPanePrepared = false
        let session = TerminalSession(
            title: pythonEnvironment.map { "Python — \($0.name)" } ?? "本机 — \(shellName)",
            kind: .local(shell: shell),
            preferences: preferences
        ) { inheritedDirectory in
            var environment = AppEnvironmentStore.shared.environment()
            environment["TERM"] = "xterm-256color"
            environment["COLORTERM"] = "truecolor"
            // Theme palettes only map ANSI indices to colors; programs still
            // need to emit ANSI sequences. These variables enable the native
            // macOS/BSD `ls` color path even when clean startup skips .zshrc.
            environment["CLICOLOR"] = "1"
            environment["LSCOLORS"] = "GxFxCxDxBxegedabagaced"
            environment["LS_COLORS"] = "di=1;36:ln=35:so=32:pi=33:ex=1;32:bd=34;46:cd=34;43:su=30;41:sg=30;46:tw=30;42:ow=30;43"
            environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
            environment["HOME"] = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
            environment["USER"] = environment["USER"] ?? NSUserName()
            environment["PATH"] = Self.localShellPath(
                environment["PATH"], cleanStartup: sessionPreferences.cleanShellStartup || pythonEnvironment != nil
            )
            let prompt = Self.prompt(for: shellName, preferences: sessionPreferences)
            environment["PS1"] = prompt
            environment["PROMPT"] = prompt
            environment["HISTFILE"] = sessionPreferences.cleanShellStartup ? "/dev/null" : environment["HISTFILE"]
            if var pythonEnvironment {
                pythonEnvironment.workingDirectory = inheritedDirectory ?? resolvedDirectory
                let bootstrap = try PythonTerminalBootstrap.prepare(
                    environment: pythonEnvironment, shell: shell, processEnvironment: environment,
                    scriptCommand: initialPanePrepared ? nil : scriptCommand
                )
                initialPanePrepared = true
                return TerminalProcessConfiguration(
                    executable: shell, arguments: bootstrap.arguments,
                    environment: bootstrap.environment.map { "\($0.key)=\($0.value)" }.sorted(),
                    execName: shellName, currentDirectory: pythonEnvironment.workingDirectory,
                    resource: TerminalConnectionResource(temporaryURL: bootstrap.directory)
                )
            }
            return TerminalProcessConfiguration(
                executable: shell,
                arguments: Self.shellArguments(for: shellName, cleanStartup: sessionPreferences.cleanShellStartup),
                environment: environment.map { "\($0.key)=\($0.value)" }.sorted(),
                execName: sessionPreferences.cleanShellStartup ? shellName : "-\(shellName)",
                currentDirectory: inheritedDirectory ?? resolvedDirectory,
                resource: nil
            )
        }
        launchConfigurations[session.id] = .local(directory: resolvedDirectory, shell: shell, python: pythonEnvironment)
        sessions.append(session)
        observe(session)
        configureAI(for: session)
        if selects { selectedSessionID = session.id }
        return session
    }

    static func localShellPath(_ inherited: String?, cleanStartup: Bool) -> String {
        let defaults = [
            "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/local/sbin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ]
        guard let inherited, !inherited.isEmpty else { return defaults.joined(separator: ":") }
        guard cleanStartup else { return inherited }

        // GUI launches can have a system-only PATH. Clean shells skip path_helper
        // and brew shellenv, so append missing directories after user-managed paths.
        let existing = Set(inherited.split(separator: ":").map(String.init))
        return ([inherited] + defaults.filter { !existing.contains($0) }).joined(separator: ":")
    }

    private static func shellArguments(for shellName: String, cleanStartup: Bool) -> [String] {
        guard cleanStartup else { return [] }
        switch shellName {
        case "zsh": return ["-f"]
        case "bash": return ["--noprofile", "--norc"]
        default: return []
        }
    }

    static func prompt(for shellName: String, preferences: TerminalPreferences) -> String {
        guard shellName == "zsh" || shellName == "bash" else { return "$ " }
        let isZsh = shellName == "zsh"
        let accentStart = isZsh ? "%F{blue}" : "\\[\\e[34m\\]"
        let accentEnd = isZsh ? "%f" : "\\[\\e[0m\\]"
        switch preferences.promptStyle {
        case .contextual:
            return isZsh
                ? "%F{magenta}%n@%m%f  %F{blue}%~%f\n%(?.%F{green}.%F{red})❯%f "
                : "\\[\\e[35m\\]\\u@\\h\\[\\e[0m\\]  \\[\\e[34m\\]\\w\\[\\e[0m\\]\\n\\[\\e[$(if [ $? -eq 0 ]; then printf 32; else printf 31; fi)m\\]❯\\[\\e[0m\\] "
        case .chevron:
            return "\(accentStart)❯\(accentEnd) "
        case .custom:
            return preferences.customPrompt.isEmpty ? "❯ " : preferences.customPrompt
        case .userAndHost:
            return isZsh
                ? "\(accentStart)%n@%m\(accentEnd) %# "
                : "\(accentStart)\\u@\\h\(accentEnd) \\$ "
        case .compactPath:
            return isZsh
                ? "\(accentStart)%1~ ❯\(accentEnd) "
                : "\(accentStart)\\W ❯\(accentEnd) "
        }
    }

    private func observe(_ session: TerminalSession) {
        session.onReviewPane = { [weak self, weak session] paneID in
            guard let self, let session, self.session(id: session.id) === session, session.pane(id: paneID) != nil else { return }
            if let maximized = session.maximizedPaneID, maximized != paneID { session.toggleMaximize(maximized) }
            self.select(session.id)
            session.activate(paneID)
        }
        sessionObservers[session.id] = session.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    private func configureAI(for session: TerminalSession) {
        session.onAskAISelection = { [weak self] selection, sessionID in
            guard let self else { return }
            self.select(sessionID)
            self.aiCopilot.askAI(selection: selection, sessionID: sessionID)
        }
    }

    private func buildAIContext(sessionID: UUID, selection: String?) async -> TerminalAIContext? {
        guard let session = session(id: sessionID) else { return nil }
        let settings = aiSettings
        let includeAutomaticContext = settings.terminalContextEnabled
        let shell: String?
        let remoteHost: String?
        let username: String?
        let hostname: String?
        let type: String
        switch session.kind {
        case .local(let value):
            shell = URL(fileURLWithPath: value).lastPathComponent
            remoteHost = nil
            username = NSUserName()
            hostname = Host.current().localizedName
            type = "local"
        case .ssh(_, let endpoint):
            shell = nil
            remoteHost = endpoint
            let endpointParts = endpoint.split(separator: "@", maxSplits: 1).map(String.init)
            username = endpointParts.count == 2 ? endpointParts[0] : nil
            hostname = endpointParts.count == 2
                ? endpointParts[1].split(separator: ":").first.map(String.init)
                : endpoint
            type = "ssh"
        }
        let rawOutput = includeAutomaticContext && settings.recentOutputEnabled ? session.recentOutput : nil
        let rawSelection = selection.map { String($0.prefix(20_000)) }
        let rawCommand = includeAutomaticContext ? session.lastAICommand : nil
        if !includeAutomaticContext && rawSelection == nil { return nil }
        let redact = settings.secretRedactionEnabled
        let processed = await Task.detached(priority: .utility) {
            let output = rawOutput.map(Self.cleanTerminalOutput)
            return (
                rawSelection.map { redact ? TerminalAISecretRedactor.redact($0) : $0 },
                output.map { redact ? TerminalAISecretRedactor.redact($0) : $0 },
                rawCommand.map { redact ? TerminalAISecretRedactor.redact($0) : $0 }
            )
        }.value
        return TerminalAIContext(
            includesSessionMetadata: includeAutomaticContext,
            sessionID: session.id,
            sessionType: type,
            shell: includeAutomaticContext ? shell : nil,
            workingDirectory: includeAutomaticContext ? session.workingDirectory : nil,
            username: includeAutomaticContext ? username : nil,
            hostname: includeAutomaticContext ? hostname : nil,
            remoteHost: includeAutomaticContext ? remoteHost : nil,
            selectedText: processed.0,
            lastCommand: processed.2,
            lastExitCode: includeAutomaticContext ? session.lastAIExitCode : nil,
            recentOutput: includeAutomaticContext ? processed.1 : nil
        )
    }

    nonisolated private static func cleanTerminalOutput(_ value: String) -> String {
        var output = value
        let patterns = [#"\x1B\[[0-?]*[ -/]*[@-~]"#, #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)"#]
        for pattern in patterns {
            output = output.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).suffix(200)
        return String(lines.joined(separator: "\n").suffix(20_000))
    }
}
