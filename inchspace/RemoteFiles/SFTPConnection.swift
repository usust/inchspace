import CryptoKit
import Foundation

/// Keeps the process, password lookup and trust store replaceable together for offline tests.
@MainActor
struct SFTPTransport {
    let knownHostsURL: URL
    let password: @MainActor (UUID) throws -> String
    var writeHelper: @MainActor (Data, URL, Data.WritingOptions) throws -> Void = { try $0.write(to: $1, options: $2) }
    let run: @MainActor (String, [String], Data?, [String: String]?, CancellableProcess?) async throws -> ProcessResult

    static let system = SFTPTransport(
        knownHostsURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "inchspace/RemoteFiles/known_hosts"),
        password: RunnerServerCredentialStore.password(for:),
        run: { executable, arguments, input, environment, cancellation in
            // Bound connection setup and control commands without imposing a
            // wall-clock limit on file transfers.
            try await OpenSSHProcess.run(executable: executable, arguments: arguments, input: input,
                                         environment: environment, cancellation: cancellation,
                                         timeout: executable == "/usr/bin/sftp" ? nil : .seconds(120))
        }
    )

    var knownHosts: [String] {
        ((try? String(contentsOf: knownHostsURL, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func trust(_ request: PendingHostTrust) throws {
        try FileManager.default.createDirectory(at: knownHostsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let token = request.keyLine.split(separator: " ").first
        var lines = knownHosts.filter { $0.split(separator: " ").first != token }
        lines.append(request.keyLine)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: knownHostsURL, options: .atomic)
    }
}

/// A single OpenSSH login. A forwarded target owns a separate login for its gateway.
@MainActor
final class SFTPConnection {
    let server: Server
    let credential: SSHCredential?
    private let jump: SFTPConnection?
    private let transport: SFTPTransport
    private let directory: URL
    private var scopedKey: URL?
    private var identityArguments: [String] = []
    private var masterTask: Task<Void, Error>?
    private var askpassURL: URL?
    private var cleanupTask: Task<Void, Never>?
    private var verifiedKey: String?
    private var started = false
    private var closed = false

    init(server: Server, credential: SSHCredential?, jump: SFTPConnection? = nil,
         controlSuffix: String, transport: SFTPTransport) throws {
        if let credential, credential.serverID != server.id {
            throw RemoteFileError.processFailed("服务器凭据与 \(server.endpoint) 不匹配，请检查服务器配置。")
        }
        self.server = server
        self.credential = credential
        self.jump = jump
        self.transport = transport
        // macOS limits UNIX sockets to 104 bytes, including OpenSSH's temporary suffix.
        // An exclusive 0700 directory also isolates concurrent tabs using the same gateway.
        let suffix = controlSuffix.prefix(8).filter { $0.isASCII && $0.isHexDigit }
        directory = URL(fileURLWithPath: "/tmp/inch-sftp-\(UUID().uuidString)-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    var controlPath: String { directory.appending(path: "ctl").path }
    var verified: Bool { !closed && verifiedKey != nil && (jump?.verified ?? true) }

    /// Resume records must follow the exact public keys pinned for this login, even if
    /// another tab changes the trust store. Server IDs and endpoints are checked separately.
    var verifiedTransferHostID: String? {
        guard verified, let verifiedKey else { return nil }
        var record = "sftp-transfer-v1\ntarget \(verifiedKey)"
        if let jumpKey = jump?.verifiedKey { record += "\njump \(jumpKey)" }
        return SHA256.hash(data: Data(record.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private var pinnedKeys: URL { directory.appending(path: "known_hosts") }
    private var endpoint: String { "\(server.user)@\(server.host)" }
    private var hostToken: String {
        guard let jump else { return server.port == 22 ? server.host : "[\(server.host)]:\(server.port)" }
        // The same private address can identify different machines behind different gateways.
        return "[\(server.host)]:\(server.port)-via-[\(jump.server.host)]:\(jump.server.port)".lowercased()
    }

    private func removeAskpass() {
        guard let askpassURL else { return }
        try? FileManager.default.removeItem(at: askpassURL)
        self.askpassURL = nil
    }

    func cancelAuthentication() {
        masterTask?.cancel()
        removeAskpass()
        jump?.cancelAuthentication()
    }

    @discardableResult
    func close() -> Task<Void, Never> {
        if let cleanupTask { return cleanupTask }
        closed = true
        cancelAuthentication()
        let exitArguments = controlArguments("exit")
        // Stop authentication on both hops now, but release the target before its gateway.
        let cleanup = Task { @MainActor [masterTask, transport, directory, started, jump] in
            _ = try? await masterTask?.value
            if started { _ = try? await transport.run("/usr/bin/ssh", exitArguments, nil, nil, nil) }
            try? FileManager.default.removeItem(at: directory)
            if let jump { await jump.close().value }
        }
        cleanupTask = cleanup
        return cleanup
    }

    isolated deinit {
        scopedKey?.stopAccessingSecurityScopedResource()
        _ = close()
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        if closed { throw CancellationError() }
    }

    func prepare() async throws {
        verifiedKey = nil
        if let jump {
            try await jump.verifyHost(label: "跳板机 · \(jump.hostToken)")
            do { try await jump.ensureMaster() }
            catch let error as RemoteFileError {
                throw RemoteFileError.processFailed("跳板机 \(jump.hostToken) 连接失败。\(error.localizedDescription)")
            }
        }
        try await verifyHost(label: jump == nil ? hostToken : "目标服务器 · \(server.endpoint)")
    }

    nonisolated static func algorithmLabel(for publicKey: String) -> String {
        publicKey.prefix { !$0.isWhitespace }.replacingOccurrences(of: "ssh-", with: "").uppercased()
    }

    private func verifyHost(label: String) async throws {
        try checkActive()
        let key = try await readHostKey()
        try checkActive()
        let line = "\(hostToken) \(key)"
        let matching = transport.knownHosts.filter { $0.split(separator: " ").first == Substring(hostToken) }
        if !matching.contains(line) {
            let result = try await transport.run("/usr/bin/ssh-keygen", ["-lf", "-", "-E", "sha256"], Data((line + "\n").utf8), nil, nil)
            guard result.status == 0, let fingerprint = result.output.split(separator: " ").dropFirst().first else {
                throw RemoteFileError.processFailed("无法计算服务器指纹。")
            }
            let algorithm = Self.algorithmLabel(for: key)
            let request = PendingHostTrust(host: label, algorithm: algorithm, fingerprint: String(fingerprint),
                                           keyLine: line, changed: !matching.isEmpty)
            throw request.changed ? RemoteFileError.hostKeyChanged(request) : RemoteFileError.hostNotTrusted(request)
        }

        // Pin this login to the exact key we checked, even if another tab later changes the trust store.
        try Data((line + "\n").utf8).write(to: pinnedKeys, options: .atomic)
        if let credential, credential.authentication == .sshKey {
            let resolved = try credential.keyBookmark.map(SecurityScopedBookmarkService.resolve)
            let path = resolved?.path ?? credential.keyPath
            guard !path.isEmpty else { throw RemoteFileError.processFailed("\(label) 未配置 SSH 密钥。") }
            if let resolved, resolved.startAccessingSecurityScopedResource() { scopedKey = resolved }
            // An inaccessible -i file must not enable OpenSSH's default identity files.
            identityArguments = ["-o", "IdentityFile=none", "-o", "IdentitiesOnly=yes", "-i", path]
        }
        verifiedKey = key
    }

    private var forwardingArguments: [String] {
        guard let jump else { return [] }
        // A missing master must fail closed. Never reconnect using a different identity or route.
        // The long-lived forward must not keep the launcher's output pipe open after ssh -f.
        let proxy = "/usr/bin/ssh -F /dev/null -S \(jump.controlPath) -o BatchMode=yes -o ProxyCommand=/usr/bin/false"
            + " -W '[%h]:%p' -p \(jump.server.port) \(jump.server.host) 2>/dev/null"
        return ["-o", "ProxyCommand=\(proxy)", "-o", "HostKeyAlias=\(hostToken)"]
    }

    private func readHostKey() async throws -> String {
        let timeout = String(max(2, server.connectionTimeout))
        if jump == nil {
            let scan = try await transport.run("/usr/bin/ssh-keyscan", ["-T", timeout, "-p", String(server.port), server.host], nil, nil, nil)
            let keys = scan.output.split(separator: "\n").compactMap { line -> String? in
                let parts = line.split(separator: " ")
                guard !line.hasPrefix("#"), parts.count == 3 else { return nil }
                return "\(parts[1]) \(parts[2])"
            }
            guard let key = keys.first(where: { $0.hasPrefix("ssh-ed25519 ") }) ?? keys.first(where: { $0.hasPrefix("ecdsa-") }) ?? keys.first else {
                throw RemoteFileService.connectionError(scan.output.isEmpty ? "无法从服务器读取 Host Key。" : scan.output)
            }
            return key
        }

        // ssh-keyscan cannot use a proxy. Ask OpenSSH for the public key during the strict
        // host check via stdio forwarding. The helper emits no trusted records to stdout.
        let capture = directory.appending(path: "capture")
        let keyURL = capture.appendingPathExtension("key")
        let script = #"if [ "$1" = HOSTNAME ]; then printf '%s %s\n' "$2" "$3" > "$0.key"; fi"#
        try Data(script.utf8).write(to: capture)
        let args = ["-F", "/dev/null", "-o", "StrictHostKeyChecking=yes", "-o", "GlobalKnownHostsFile=/dev/null",
                    "-o", "UserKnownHostsFile=/dev/null", "-o", "KnownHostsCommand=/bin/sh \(capture.path) %I %t %K",
                    "-o", "BatchMode=yes", "-o", "PreferredAuthentications=none", "-o", "ConnectTimeout=\(timeout)"]
            + forwardingArguments + ["-p", String(server.port), endpoint]
        let result = try await transport.run("/usr/bin/ssh", args, nil, nil, nil)
        guard let key = try? String(contentsOf: keyURL, encoding: .utf8).trimmingCharacters(in: .newlines),
              key.split(whereSeparator: \.isWhitespace).count == 2, !key.contains(where: \.isNewline) else {
            throw RemoteFileService.connectionError(result.output.isEmpty ? "无法通过跳板机读取目标服务器 Host Key。" : result.output)
        }
        return key
    }

    private var options: [String] {
        ["-F", "/dev/null", "-o", "StrictHostKeyChecking=yes", "-o", "GlobalKnownHostsFile=/dev/null",
         "-o", OpenSSHProcess.configurationOption("UserKnownHostsFile", value: pinnedKeys.path),
         "-o", "ConnectTimeout=\(max(1, server.connectionTimeout))", "-o", "ServerAliveInterval=\(max(0, server.keepAliveInterval))"]
            + forwardingArguments
    }

    private func controlArguments(_ operation: String) -> [String] {
        ["-F", "/dev/null", "-S", controlPath, "-p", String(server.port), "-O", operation, endpoint]
    }

    /// Batch SFTP cannot prompt for a password. A separate master also lets the forwarding
    /// subprocess use the gateway without inheriting the target's authentication method.
    private func ensureMaster() async throws {
        try checkActive()
        guard verified else { throw RemoteFileError.noServer }
        // The connection owns authentication. Cancelling one transfer must not cancel
        // another transfer waiting for the same idle master to restart.
        if let masterTask {
            try await masterTask.value
        } else {
            let task = Task { try await self.startMasterIfNeeded() }
            masterTask = task
            defer { masterTask = nil }
            try await task.value
        }
        try checkActive()
    }

    private func startMasterIfNeeded() async throws {
        try checkActive()
        if started {
            let check = try await transport.run("/usr/bin/ssh", controlArguments("check"), nil, nil, nil)
            try checkActive()
            if check.status == 0 { return }
            try? FileManager.default.removeItem(atPath: controlPath)
        }
        var args = ["-M", "-N", "-f", "-S", controlPath, "-o", "ControlPersist=60"] + options
        var environment = RemoteFileService.sftpEnvironment
        defer { removeAskpass() }
        if credential?.authentication == .password {
            let password = try transport.password(server.id)
            let url = directory.appending(path: "askpass-\(UUID().uuidString)")
            askpassURL = url
            let contents = Data("#!/bin/sh\nprintf '%s\\n' \(FileSyncTask.shellQuote(password))\n".utf8)
            do {
                try transport.writeHelper(contents, url, [.atomic, .completeFileProtection])
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            } catch CocoaError.fileWriteNoPermission {
                throw RemoteFileError.processFailed("无法创建受保护的 SFTP 登录文件。请解锁 Mac 或检查临时目录权限后重试。")
            }
            environment["SSH_ASKPASS"] = url.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["DISPLAY"] = "inchspace:0"
            args += ["-o", "BatchMode=no", "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive",
                     "-o", "NumberOfPasswordPrompts=1"]
        } else {
            args += ["-o", "BatchMode=yes"] + identityArguments
        }
        started = true
        let result = try await transport.run("/usr/bin/ssh", args + ["-p", String(server.port), endpoint], nil, environment, nil)
        try checkActive()
        guard result.status == 0 else { throw RemoteFileService.connectionError(result.output) }
    }

    func run(_ commands: String, cancellation: CancellableProcess?) async throws -> ProcessResult {
        try checkActive()
        try cancellation?.checkCancellation()
        guard verified else { throw RemoteFileError.noServer }
        if started, let jump {
            try await jump.ensureMaster()
            try cancellation?.checkCancellation()
        }
        var args = ["-q", "-b", "-", "-o", "BatchMode=yes", "-o", "ControlMaster=auto", "-o", "ControlPersist=60",
                    "-o", OpenSSHProcess.configurationOption("ControlPath", value: controlPath)] + options
        if credential?.authentication == .password {
            try await ensureMaster()
            args += ["-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=none"]
        } else {
            args += identityArguments
        }
        try checkActive()
        try cancellation?.checkCancellation()
        started = true
        let destination = server.host.contains(":") ? "\(server.user)@[\(server.host)]" : endpoint
        return try await transport.run("/usr/bin/sftp", args + ["-P", String(server.port), destination], Data(commands.utf8),
                                       RemoteFileService.sftpEnvironment, cancellation)
    }
}
