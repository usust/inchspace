import Foundation

struct TerminalProcessConfiguration {
    let executable: String
    let arguments: [String]
    let environment: [String]?
    let execName: String?
    let currentDirectory: String?
    let resource: TerminalConnectionResource?
}

final class TerminalConnectionResource {
    private let securityScopedURL: URL?
    private let temporaryURL: URL?
    private var isFinished = false

    init(securityScopedURL: URL? = nil, temporaryURL: URL? = nil) {
        self.securityScopedURL = securityScopedURL
        self.temporaryURL = temporaryURL
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        securityScopedURL?.stopAccessingSecurityScopedResource()
        if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
    }

    deinit { finish() }
}

enum SSHConnectionManager {
    struct PreparedConnection {
        let arguments: [String]
        let environment: [String: String]
        let resource: TerminalConnectionResource
    }

    static func configuration(
        server: Server,
        credential: SSHCredential?,
        jumpHost: Server?,
        directory: String? = nil
    ) throws -> TerminalProcessConfiguration {
        if let directory, !directory.hasPrefix("/") || directory.rangeOfCharacter(from: .controlCharacters) != nil {
            throw SSHConnectionPreparationError.invalidDirectory
        }
        let connection = try prepare(server: server, credential: credential, jumpHost: jumpHost) {
            try RunnerServerCredentialStore.password(for: $0)
        }
        var arguments = connection.arguments
        if let directory {
            // Request a PTY for the remote command. The shell only starts after cd
            // succeeds, without typing anything into an existing login or password prompt.
            arguments.insert("-t", at: 0)
            arguments.append("cd \(FileSyncTask.shellQuote(directory)) && exec \"$SHELL\" -l")
        }
        return TerminalProcessConfiguration(
            executable: "/usr/bin/ssh",
            arguments: arguments,
            environment: connection.environment.map { "\($0.key)=\($0.value)" }.sorted(),
            execName: "ssh",
            currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            resource: connection.resource
        )
    }

    static func prepare(server: Server, credential: SSHCredential?, jumpHost: Server?, forProbe: Bool = false,
                        writeHelper: @MainActor (Data, URL, Data.WritingOptions) throws -> Void = { try $0.write(to: $1, options: $2) },
                        password: @MainActor (UUID) throws -> String) throws -> PreparedConnection {
        var server = server
        server.host = server.host.trimmingCharacters(in: .whitespacesAndNewlines)
        server.user = server.user.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeout = forProbe ? min(server.connectionTimeout, 8) : server.connectionTimeout
        var arguments = [
            "-o", "ConnectTimeout=\(max(1, timeout))",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ServerAliveInterval=\(max(0, server.keepAliveInterval))",
            "-p", String(server.port)
        ]
        var environment = AppEnvironmentStore.shared.environment()
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        if forProbe {
            // Apply the same single-hop and forwarding checks as SFTP before preparing any credentials.
            try SFTPJumpHost.validate(jumpHost.map { SFTPJumpHost(server: $0, credential: nil) }, for: server)
            arguments += ["-o", credential?.authentication == .password ? "BatchMode=no" : "BatchMode=yes"]
            environment["SSH_ASKPASS_REQUIRE"] = "never"
        }

        var scopedURL: URL?
        var askPassURL: URL?

        if let credential {
            switch credential.authentication {
            case .sshKey:
                guard !credential.keyPath.isEmpty else {
                    throw SSHConnectionPreparationError.missingKey
                }
                let keyURL = try credential.keyBookmark.map(SecurityScopedBookmarkService.resolve)
                    ?? URL(fileURLWithPath: credential.keyPath)
                if keyURL.startAccessingSecurityScopedResource() { scopedURL = keyURL }
                arguments += ["-i", keyURL.path]
            case .password:
                let password = try password(server.id)
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("inchspace-terminal-askpass-\(UUID().uuidString).sh")
                let escaped = password.replacingOccurrences(of: "'", with: "'\\''")
                let script = "#!/bin/sh\nprintf '%s\\n' '\(escaped)'\n"
                do {
                    try writeHelper(Data(script.utf8), url, [.atomic, .completeFileProtection])
                    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    throw error
                }
                askPassURL = url
                environment["SSH_ASKPASS"] = url.path
                environment["SSH_ASKPASS_REQUIRE"] = "force"
                environment["DISPLAY"] = "inchspace:0"
                arguments += ["-o", "NumberOfPasswordPrompts=1"]
            case .agent:
                break
            }
        }

        if let jumpHost, forProbe, credential?.authentication == .password {
            // -J inherits the target's password helper. Isolate the noninteractive gateway
            // login and allow only its own configured keys or agent to authenticate it.
            let user = FileSyncTask.shellQuote(jumpHost.user.replacingOccurrences(of: "%", with: "%%"))
            let host = FileSyncTask.shellQuote(jumpHost.host)
            let proxy = "/usr/bin/env -u SSH_ASKPASS -u SSH_ASKPASS_REQUIRE /usr/bin/ssh -o BatchMode=yes"
                + " -W '[%h]:%p' -p \(jumpHost.port) -l \(user) \(host)"
            arguments += ["-o", "ProxyCommand=\(proxy)"]
        } else if let jumpHost {
            arguments += ["-J", "\(jumpHost.user.trimmingCharacters(in: .whitespacesAndNewlines))@\(jumpHost.host.trimmingCharacters(in: .whitespacesAndNewlines)):\(jumpHost.port)"]
        }
        arguments.append("\(server.user)@\(server.host)")

        return PreparedConnection(
            arguments: arguments,
            environment: environment,
            resource: TerminalConnectionResource(securityScopedURL: scopedURL, temporaryURL: askPassURL)
        )
    }
}

private enum SSHConnectionPreparationError: LocalizedError {
    case missingKey
    case invalidDirectory

    var errorDescription: String? {
        switch self {
        case .missingKey: "该服务器没有可用的 SSH 私钥。"
        case .invalidDirectory: "无法打开此 SSH 目录，请选择不含控制字符的远程绝对路径。"
        }
    }
}
