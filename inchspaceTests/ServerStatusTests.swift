import XCTest
@testable import inchspace

@MainActor
final class ServerStatusTests: XCTestCase {
    private func check(authentication: ServerAuthentication? = .agent,
                       run: @escaping ServerManager.ProbeCommand) async throws -> ServerStatus {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        let server = Server(name: "测试", host: "test.invalid", user: "dev", credentialID: UUID())
        let credentials = authentication.map { [SSHCredential(id: server.credentialID, serverID: server.id, authentication: $0)] } ?? []
        try persistence.save(ServerLibrary(servers: [server], credentials: credentials))
        let store = SSHCredentialStore(storedPassword: { _ in nil })
        let manager = ServerManager(persistence: persistence, credentialStore: store, runProbe: run)
        await manager.refreshAllStatus()
        let status = try XCTUnwrap(manager.statuses[server.id])
        XCTAssertNotNil(status.checkedAt)
        return status
    }

    func testOpenPortAndRejectedSSHLoginNeverReportOnlineOrRetry() async throws {
        var commands: [String] = []
        let status = try await check { executable, _, _ in
            commands.append(executable)
            if executable == "/usr/bin/nc" { return ProcessResult(status: 0, output: "") }
            return ProcessResult(status: 255, output: "Permission denied")
        }
        XCTAssertEqual(commands, ["/usr/bin/nc", "/usr/bin/ssh"])
        XCTAssertEqual(status.availability, .connectionFailed)
        XCTAssertTrue(status.isStale(at: try XCTUnwrap(status.checkedAt).addingTimeInterval(300)))
    }

    func testClosedPortIsOfflineAndDoesNotAttemptLogin() async throws {
        let status = try await check { executable, _, _ in
            XCTAssertEqual(executable, "/usr/bin/nc")
            return ProcessResult(status: 1, output: "")
        }
        XCTAssertEqual(status.availability, .offline)
    }

    func testPasswordProbeUsesOnlyConfiguredJumpAndIsolatesTargetCredentials() throws {
        let gateway = Server(name: "跳板", host: "jump.invalid", user: "dev", port: 2222, credentialID: UUID())
        let target = Server(name: "主机", host: "private.invalid", user: "test", credentialID: UUID(), jumpHostID: gateway.id)
        let credential = SSHCredential(id: target.credentialID, serverID: target.id, authentication: .password)
        XCTAssertThrowsError(try SSHConnectionManager.prepare(server: target, credential: credential, jumpHost: nil, forProbe: true) { _ in
            XCTFail("缺少跳板机时不应读取目标凭据")
            return ""
        })
        var writes: [URL] = []
        let connection = try SSHConnectionManager.prepare(server: target, credential: credential, jumpHost: gateway, forProbe: true,
                                                          writeHelper: { _, url, options in
            XCTAssertEqual(options, [.atomic, .completeFileProtection])
            writes.append(url)
            // Exercise the real file mode and cleanup without requiring system file protection in the test host.
            try Data().write(to: url, options: .withoutOverwriting)
        }) { id in
            XCTAssertEqual(id, target.id)
            return "test-only"
        }
        defer { connection.resource.finish() }
        let proxy = try XCTUnwrap(connection.arguments.first { $0.hasPrefix("ProxyCommand=") })
        XCTAssertTrue(proxy.contains("-u SSH_ASKPASS"))
        XCTAssertTrue(proxy.contains("BatchMode=yes"))
        XCTAssertTrue(proxy.contains(gateway.host))
        XCTAssertTrue(proxy.contains("-p 2222"))
        XCTAssertFalse(connection.arguments.contains("-J"))
        XCTAssertEqual(connection.environment["SSH_ASKPASS_REQUIRE"], "force")
        XCTAssertEqual(connection.arguments.last, "test@private.invalid")
        XCTAssertEqual(writes.count, 1)
        let marker = try XCTUnwrap(writes.first)
        XCTAssertEqual(connection.environment["SSH_ASKPASS"], marker.path)
        XCTAssertTrue(try Data(contentsOf: marker).isEmpty)
        let attributes = try FileManager.default.attributesOfItem(atPath: marker.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
        connection.resource.finish()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testProtectedWriteDenialCleansUpAndAbortsWithoutRetrying() throws {
        let target = Server(name: "主机", host: "private.invalid", user: "test", credentialID: UUID())
        let credential = SSHCredential(id: target.credentialID, serverID: target.id, authentication: .password)
        var writes: [URL] = []
        XCTAssertThrowsError(try SSHConnectionManager.prepare(server: target, credential: credential, jumpHost: nil, forProbe: true,
                                                             writeHelper: { _, url, options in
            XCTAssertEqual(options, [.atomic, .completeFileProtection])
            writes.append(url)
            try Data().write(to: url, options: .withoutOverwriting)
            throw CocoaError(.fileWriteNoPermission)
        }, password: { _ in "test-only" })) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission)
        }
        XCTAssertEqual(writes.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(writes.first).path))
    }

    func testCancelledCheckRestoresPreviousStatus() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        let server = Server(name: "测试", host: "test.invalid", user: "dev", credentialID: UUID())
        try persistence.save(ServerLibrary(servers: [server]))
        let manager = ServerManager(persistence: persistence) { _, _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            throw CancellationError()
        }
        let failed = try XCTUnwrap(manager.terminalFailureHandler(for: server))
        failed()
        let previous = try XCTUnwrap(manager.statuses[server.id])
        await Task { await manager.refreshStatus(for: server) }.value
        XCTAssertEqual(manager.statuses[server.id]?.availability, .connectionFailed)
        XCTAssertEqual(manager.statuses[server.id]?.checkedAt, previous.checkedAt)
    }

    func testMissingCredentialsAndInvalidResponsesAreInconclusive() async throws {
        for method: ServerAuthentication? in [nil, .password, .sshKey] {
            let status = try await check(authentication: method) { executable, _, _ in
                XCTAssertEqual(executable, "/usr/bin/nc")
                return ProcessResult(status: 0, output: "")
            }
            XCTAssertEqual(status.availability, .error)
        }
        let invalid = try await check { _, _, _ in ProcessResult(status: 0, output: "Login disabled") }
        XCTAssertEqual(invalid.availability, .error)
        let failed = try await check { executable, _, _ in
            if executable == "/usr/bin/nc" { return ProcessResult(status: 0, output: "") }
            throw CocoaError(.fileReadNoPermission)
        }
        XCTAssertEqual(failed.availability, .error)
    }

    func testVerifiedSSHWithoutMetricsIsOnlineForOneCheckInterval() async throws {
        let status = try await check { executable, arguments, _ in
            if executable == "/usr/bin/nc" { return ProcessResult(status: 0, output: "") }
            XCTAssertTrue(arguments.contains("BatchMode=yes"))
            return ProcessResult(status: 0, output: "__INCHSPACE_OS__|Linux|debian|none\n")
        }
        XCTAssertEqual(status.availability, .online)
        XCTAssertEqual(status.detectedSystem, .debian)
        XCTAssertNil(status.cpuPercent)
        let checkedAt = try XCTUnwrap(status.checkedAt)
        XCTAssertFalse(status.isStale(at: checkedAt.addingTimeInterval(299)))
        XCTAssertTrue(status.isStale(at: checkedAt.addingTimeInterval(300)))
    }

    func testUnsupportedUnixCommandFallsBackToWindowsProbe() async throws {
        let status = try await check { executable, arguments, _ in
            if executable == "/usr/bin/nc" { return ProcessResult(status: 0, output: "") }
            if arguments.last?.hasPrefix("powershell ") == true {
                return ProcessResult(status: 0, output: "__INCHSPACE_WINDOWS__|Windows Server\r\n")
            }
            return ProcessResult(status: 1, output: "Unknown command")
        }
        XCTAssertEqual(status.availability, .online)
        XCTAssertEqual(status.detectedSystem, .windows)
    }
}
