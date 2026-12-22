import Foundation
import Testing
@testable import inchspace

@MainActor
final class SFTPJumpHostTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let gateway = Server(name: "Jump", host: "jump.test", user: "admin", port: 2201, credentialID: UUID())
    private lazy var target = Server(name: "Private", host: "private.test", user: "dev", port: 2222,
                                     credentialID: UUID(), jumpHostID: gateway.id)
    private var gatewayKey = "gateway-key"
    private var targetKey = "target-key"
    private var failGateway = false
    private var failForward = false
    private var expiredMaster: String?
    private var onRestart: (() async -> Void)?
    private var commands: [[String]] = []
    private var passwords: [UUID] = []
    private var helpers: [String] = []
    private var helperFixtures: [String: Data] = [:]

    deinit { try? FileManager.default.removeItem(at: root) }

    private func credential(_ server: Server, _ authentication: ServerAuthentication) -> SSHCredential {
        SSHCredential(id: server.credentialID, serverID: server.id, authentication: authentication, keyPath: "/fake/\(server.name) key")
    }

    private var transport: SFTPTransport {
        SFTPTransport(knownHostsURL: root.appending(path: "known_hosts"), password: { id in
            self.passwords.append(id)
            return "fake-\(id)"
        }, writeHelper: { [self] bytes, url, options in
            #expect(options == [.atomic, .completeFileProtection])
            // Keep the synthetic body in memory. A real, empty marker exercises
            // the per-connection path, mode and removal on cancellation.
            helperFixtures[url.path] = bytes
            try Data().write(to: url, options: .withoutOverwriting)
        }, run: { [self] executable, args, input, environment, _ in
            commands.append([executable] + args)
            if executable == "/usr/bin/ssh-keyscan" {
                #expect(args.last == gateway.host)
                return ProcessResult(status: 0, output: "[jump.test]:2201 ssh-ed25519 \(gatewayKey)\n")
            }
            if executable == "/usr/bin/ssh-keygen" {
                let key = String(decoding: try #require(input), as: UTF8.self)
                let fingerprint = key.contains(gatewayKey) ? "GATEWAY" : "TARGET"
                return ProcessResult(status: 0, output: "256 SHA256:\(fingerprint) (ED25519)")
            }
            if args.contains("-O") {
                let expired = args.contains("check") && args.last == expiredMaster
                return ProcessResult(status: expired ? 255 : 0, output: "")
            }
            #expect(args.contains("StrictHostKeyChecking=yes"))
            #expect(args.contains("GlobalKnownHostsFile=/dev/null"))
            if args.last == "dev@private.test" {
                let proxy = try #require(args.first { $0.hasPrefix("ProxyCommand=") })
                #expect(proxy.contains("-W '[%h]:%p'"))
                #expect(proxy.contains("-o ProxyCommand=/usr/bin/false"))
                #expect(args.contains("HostKeyAlias=[private.test]:2222-via-[jump.test]:2201"))
            }
            if let capture = args.first(where: { $0.hasPrefix("KnownHostsCommand=") }) {
                #expect(args.contains("PreferredAuthentications=none"))
                #expect(args.contains("UserKnownHostsFile=/dev/null"))
                if failForward { return ProcessResult(status: 255, output: "Connection refused") }
                // Exercise the actual public-key capture helper locally. No SSH process is launched.
                let script = String(capture.split(separator: " ")[1])
                let result = try await OpenSSHProcess.run(executable: "/bin/sh", arguments: [script, "HOSTNAME", "ssh-ed25519", targetKey])
                #expect(result.status == 0 && result.output.isEmpty)
                return ProcessResult(status: 255, output: "Host key verification failed")
            }
            let isGateway = args.last == "admin@jump.test"
            let option = try #require(args.first { $0.hasPrefix("UserKnownHostsFile=") })
            let path = String(option.dropFirst("UserKnownHostsFile=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let pin = try String(contentsOfFile: path, encoding: .utf8)
            #expect(pin.hasSuffix("ssh-ed25519 \(isGateway ? gatewayKey : targetKey)\n"))
            if let path = environment?["SSH_ASKPASS"], args.contains("-M") {
                helpers.append(path)
                let attributes = try FileManager.default.attributesOfItem(atPath: path)
                #expect(attributes[.posixPermissions] as? Int == 0o700)
                let helper = String(decoding: try #require(helperFixtures[path]), as: UTF8.self)
                #expect(helper.contains("fake-\(isGateway ? gateway.id : target.id)"))
                #expect(args.contains("PubkeyAuthentication=no"))
                #expect(!args.contains("-i"))
                if args.last == expiredMaster {
                    let hold = onRestart
                    onRestart = nil
                    await hold?()
                    expiredMaster = nil
                }
            }
            if isGateway && failGateway { return ProcessResult(status: 255, output: "Permission denied (password)") }
            return ProcessResult(status: 0, output: executable == "/usr/bin/sftp" ? "Remote working directory: /home/dev\n" : "")
        })
    }

    @Test func protectedWriteDenialStopsLoginAndCleansUpWithoutRetrying() async throws {
        try await trustBoth(service(.sshKey))
        var offline = transport
        var writes: [URL] = []
        offline.writeHelper = { _, url, options in
            #expect(options == [.atomic, .completeFileProtection])
            writes.append(url)
            try Data().write(to: url, options: .withoutOverwriting)
            throw CocoaError(.fileWriteNoPermission)
        }
        let jump = SFTPJumpHost(server: gateway, credential: credential(gateway, .password))
        let service = RemoteFileService(jumpHost: jump, transport: offline)
        do {
            _ = try await service.connect(server: target, credential: credential(target, .password))
            Issue.record("Login must stop when protected storage is unavailable")
        } catch let error as RemoteFileError {
            #expect(error.localizedDescription.contains("解锁"))
        }
        #expect(writes.count == 1)
        #expect(writes.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(!commands.contains { $0.contains("-M") || $0.first == "/usr/bin/sftp" })
        #expect(service.server == nil)
    }

    @Test func systemProtectedWriterEitherCompletesOrStopsBeforeLogin() async throws {
        try await trustBoth(service(.sshKey))
        var offline = transport
        var denied = false
        var files: [URL] = []
        offline.writeHelper = { [self] data, file, options in
            #expect(options == [.atomic, .completeFileProtection])
            files.append(file)
            do {
                try SFTPTransport.system.writeHelper(data, file, options)
            } catch CocoaError.fileWriteNoPermission {
                denied = true
                throw CocoaError(.fileWriteNoPermission)
            }
            let content = try Data(contentsOf: file)
            #expect(content == data)
            helperFixtures[file.path] = content
        }
        let jump = SFTPJumpHost(server: gateway, credential: credential(gateway, .password))
        let service = RemoteFileService(jumpHost: jump, transport: offline)
        defer { service.disconnect() }
        do {
            _ = try await service.connect(server: target, credential: credential(target, .password))
            #expect(!denied && files.count == 2)
            #expect(service.server?.id == target.id)
        } catch let error as RemoteFileError where denied {
            #expect(error.localizedDescription.contains("解锁"))
            #expect(service.server == nil)
            #expect(!commands.contains { $0.first == "/usr/bin/sftp" })
        }
        #expect(!files.isEmpty)
        #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    private func service(_ authentication: ServerAuthentication) -> RemoteFileService {
        let jump = SFTPJumpHost(server: gateway, credential: credential(gateway, authentication))
        return RemoteFileService(controlSuffix: String(repeating: "f", count: 120), jumpHost: jump, transport: transport)
    }

    private func pending(_ service: RemoteFileService) async throws -> PendingHostTrust {
        do { _ = try await service.connect(server: target, credential: credential(target, .password)) }
        catch RemoteFileError.hostNotTrusted(let request) { return request }
        catch RemoteFileError.hostKeyChanged(let request) { return request }
        throw RemoteFileError.processFailed("Expected a host trust request")
    }

    private func trustBoth(_ service: RemoteFileService) async throws {
        try service.trust(try await pending(service))
        try service.trust(try await pending(service))
        commands = []
        passwords = []
        helpers = []
    }

    @Test func verifiesGatewayThenForwardedHostAndDetectsChangesIndependently() async throws {
        let service = service(.sshKey)
        let first = try await pending(service)
        #expect(first.host.contains("跳板机") && first.host.contains("jump.test"))
        #expect(first.fingerprint == "SHA256:GATEWAY" && !first.changed)
        #expect(service.verifiedTransferHostID == nil)
        #expect(!commands.contains { $0.contains("-M") })
        try service.trust(first)

        let second = try await pending(service)
        #expect(second.host.contains("目标服务器") && second.host.contains("private.test"))
        #expect(second.fingerprint == "SHA256:TARGET" && !second.changed)
        #expect(passwords.isEmpty && service.server == nil)
        #expect(service.verifiedTransferHostID == nil)
        try service.trust(second)

        let home = try await service.connect(server: target, credential: credential(target, .password))
        #expect(home == "/home/dev" && passwords == [target.id])
        #expect(commands.contains { $0.contains("-M") && $0.contains("/fake/Jump key") && $0.contains("IdentitiesOnly=yes") })
        #expect(!commands.contains { $0.last == "dev@private.test" && $0.contains("/fake/Jump key") })
        #expect(helpers.allSatisfy { !FileManager.default.fileExists(atPath: $0) })

        targetKey = "new-target-key"
        let changedTarget = try await pending(service)
        #expect(changedTarget.changed && changedTarget.host == second.host)
        try service.trust(changedTarget)
        #expect(transport.knownHosts.count == 2 && transport.knownHosts.contains(first.keyLine))
        gatewayKey = "new-gateway-key"
        let changedGateway = try await pending(service)
        #expect(changedGateway.changed && changedGateway.host == first.host)
        #expect(passwords == [target.id])
    }

    @Test func directTransferIdentityRequiresSuccessfulLoginAndSurvivesANewService() async throws {
        try await trustBoth(service(.agent))
        let direct = RemoteFileService(transport: transport)
        #expect(direct.verifiedTransferHostID == nil)
        _ = try await direct.connect(server: gateway, credential: nil)
        let id = try #require(direct.verifiedTransferHostID)
        // Fixed fixtures protect the persisted ID format across launches and upgrades.
        #expect(id == "377ff8fd4982f346dbce2ccf02449ba3d57b75c3a9e18ba41fca0f39843013ee")
        direct.disconnect()
        #expect(direct.verifiedTransferHostID == nil)

        let reopened = RemoteFileService(controlSuffix: "1a2b", transport: transport)
        _ = try await reopened.connect(server: gateway, credential: credential(gateway, .sshKey))
        #expect(reopened.verifiedTransferHostID == id)
        failGateway = true
        await #expect(throws: RemoteFileError.self) { try await reopened.connect(server: gateway, credential: nil) }
        #expect(reopened.verifiedTransferHostID == nil)
    }

    @Test func transferIdentityIncludesBothPinnedKeysAndIgnoresNewTrustInOtherTabs() async throws {
        let first = service(.agent)
        try await trustBoth(first)
        _ = try await first.connect(server: target, credential: nil)
        let original = try #require(first.verifiedTransferHostID)
        #expect(original == "72408db8e45ae63b246a5158115f70ef3b660de318aafeea76949b3739ec13d2")

        let second = service(.sshKey)
        _ = try await second.connect(server: target, credential: credential(target, .password))
        #expect(second.verifiedTransferHostID == original)
        targetKey = "rotated-target"
        let targetChange = try await pending(second)
        #expect(second.verifiedTransferHostID == nil)
        try second.trust(targetChange)
        #expect(second.verifiedTransferHostID == nil)
        _ = try await second.connect(server: target, credential: nil)
        let updated = try #require(second.verifiedTransferHostID)
        #expect(updated != original)

        gatewayKey = "rotated-gateway"
        let gatewayChange = try await pending(second)
        #expect(second.verifiedTransferHostID == nil)
        try second.trust(gatewayChange)
        _ = try await second.connect(server: target, credential: nil)
        let bothChanged = try #require(second.verifiedTransferHostID)
        #expect(bothChanged != updated && bothChanged != original)
        #expect(first.verifiedTransferHostID == original)
    }

    @Test func simultaneousTabsIsolateBothPasswordsAndShortControlPaths() async throws {
        let first = service(.password)
        let second = service(.password)
        try await trustBoth(first)
        for tab in [first, second] {
            _ = try await tab.connect(server: target, credential: credential(target, .password))
        }
        #expect(passwords == [gateway.id, target.id, gateway.id, target.id])
        #expect(Set(helpers).count == 4)
        #expect(helpers.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
        let paths = commands.filter { $0.contains("-M") }.compactMap { args in args.firstIndex(of: "-S").map { args[$0 + 1] } }
        #expect(Set(paths).count == 4)
        #expect(paths.allSatisfy { $0.utf8.count + 18 < 104 })
        for tab in [first, second] { tab.disconnect() }
        for _ in 0..<100 where !paths.allSatisfy({ path in commands.contains { $0.contains(path) && $0.contains("exit") } }) {
            await Task.yield()
        }
        #expect(paths.allSatisfy { path in commands.contains { $0.contains(path) && $0.contains("exit") } })
    }

    @Test(arguments: ["admin@jump.test", "dev@private.test"])
    func disconnectRemovesAskpassBeforeAuthenticationReturns(endpoint: String) async throws {
        let service = service(.password)
        try await trustBoth(service)
        expiredMaster = endpoint
        var cleanup: Task<Void, Never>?
        onRestart = { [self] in
            guard let path = helpers.last else { Issue.record("Missing authentication helper"); return }
            #expect(FileManager.default.fileExists(atPath: path))
            cleanup = service.disconnectAndWait()
            #expect(!FileManager.default.fileExists(atPath: path))
        }
        await #expect(throws: CancellationError.self) {
            try await service.connect(server: target, credential: credential(target, .password))
        }
        #expect(cleanup != nil)
        await cleanup?.value
        #expect(!commands.contains { $0.first == "/usr/bin/sftp" })
    }

    @Test func quitWaitsForIdleTargetThenGatewayAndRemovesTheirDirectories() async throws {
        let service = service(.password)
        try await trustBoth(service)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(root.path, forKey: "remoteFiles.lastLocalPath")
        let workspace = RemoteFileWorkspace(defaults: defaults) { _, _ in service }
        let tab = workspace.active
        tab.requestConnection(to: target, credential: credential(target, .password),
                              jumpHost: SFTPJumpHost(server: gateway, credential: credential(gateway, .password)))
        let deadline = ContinuousClock.now + .seconds(3)
        while tab.connectionState == .connecting && ContinuousClock.now < deadline { await Task.yield() }
        try #require(tab.connectionState == .connected)
        let directories = helpers.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        try #require(directories.count == 2)
        commands.removeAll()
        await workspace.prepareForTermination()
        #expect(!workspace.hasPendingShutdownWork)
        #expect(commands.filter { $0.contains("exit") }.compactMap(\.last) == ["dev@private.test", "admin@jump.test"])
        #expect(directories.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func failedGatewayOrForwardingNeverFallsBackToDirectSFTP() async throws {
        let service = service(.password)
        try await trustBoth(service)
        failGateway = true
        await #expect(throws: RemoteFileError.self) { try await service.connect(server: target, credential: credential(target, .sshKey)) }
        #expect(!commands.contains { $0.last == "dev@private.test" })
        failGateway = false
        failForward = true
        await #expect(throws: RemoteFileError.self) { try await service.connect(server: target, credential: credential(target, .sshKey)) }
        #expect(!commands.contains { $0.first == "/usr/bin/sftp" })
        failForward = false
        _ = try await service.connect(server: target, credential: credential(target, .sshKey))
        #expect(commands.contains { $0.first == "/usr/bin/sftp" && $0.contains("/fake/Private key") && $0.contains("IdentitiesOnly=yes") })
        #expect(passwords == [gateway.id, gateway.id, gateway.id])
    }

    @Test(arguments: [true, false])
    func concurrentTransfersShareOneRestartEvenWhenFirstTransferIsCancelled(restartGateway: Bool) async throws {
        try await trustBoth(service(.password))
        let jump = try SFTPConnection(server: gateway, credential: credential(gateway, .password), controlSuffix: "1", transport: transport)
        let connection = try SFTPConnection(server: target, credential: credential(target, .password), jump: jump,
                                            controlSuffix: "1", transport: transport)
        defer { connection.close() }
        try await connection.prepare()
        _ = try await connection.run("pwd\n", cancellation: nil)
        commands = []
        passwords = []

        // Hold the first authentication open so that the second operation encounters
        // the same unavailable control socket. No timers or actual SSH processes.
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        expiredMaster = restartGateway ? "admin@jump.test" : "dev@private.test"
        onRestart = {
            started.continuation.finish()
            for await _ in resume.stream {}
        }
        let uploadToken = CancellableProcess()
        let upload = Task {
            defer { started.continuation.finish() }
            return try await connection.run("put local remote\n", cancellation: uploadToken)
        }
        for await _ in started.stream {}
        let downloadStarted = AsyncStream<Void>.makeStream()
        let download = Task {
            downloadStarted.continuation.finish()
            return try await connection.run("get remote local\n", cancellation: CancellableProcess())
        }
        for await _ in downloadStarted.stream {}
        // Let the second transfer finish its healthy gateway check before resuming the target.
        if !restartGateway { await Task.yield() }
        if restartGateway { upload.cancel() } else { uploadToken.cancel() }
        resume.continuation.finish()

        await #expect(throws: CancellationError.self) { try await upload.value }
        let result = try await download.value
        #expect(result.status == 0)
        #expect(passwords == [restartGateway ? gateway.id : target.id])
        #expect(commands.filter { $0.contains("-M") }.count == 1)
        #expect(commands.filter { $0.first == "/usr/bin/sftp" }.count == 1)
    }

    @Test func resolvesOnlyValidSavedSingleHopBeforeStartingAnyProcesses() async throws {
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        let key = credential(gateway, .sshKey)
        try persistence.save(ServerLibrary(servers: [gateway, target], credentials: [key]))
        let manager = ServerManager(persistence: persistence)
        #expect(try manager.sftpJumpHost(for: gateway) == nil)
        let saved = try #require(try manager.sftpJumpHost(for: target))
        #expect(saved.server.id == gateway.id && saved.credential == key)
        var missing = target
        missing.jumpHostID = UUID()
        #expect(throws: RemoteFileError.self) { try manager.sftpJumpHost(for: missing) }
        var nested = gateway
        nested.jumpHostID = UUID()
        var malformed = gateway
        malformed.host = "invalid host"
        for jump in [nil, target, nested, malformed] {
            let service = RemoteFileService(jumpHost: jump.map { SFTPJumpHost(server: $0, credential: nil) }, transport: transport)
            await #expect(throws: RemoteFileError.self) { try await service.connect(server: target, credential: nil) }
        }
        #expect(commands.isEmpty && passwords.isEmpty)
    }
}
