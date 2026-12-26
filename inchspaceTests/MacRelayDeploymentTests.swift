import CryptoKit
import Foundation
import XCTest
@testable import inchspace

@MainActor
final class MacRelayDeploymentTests: XCTestCase {
    private typealias Deployment = MacRelayDeployment
    private let revision = String(repeating: "e", count: 64)
    private let pin = String(repeating: "b", count: 64)
    private let token = String(repeating: "c", count: 64)
    private let device = String(repeating: "f", count: 64)
    private let empty = "relay-v1 amd64 252 empty no new\n"
    private var endpoint: MacRelayEndpoint { .init(host: "203.0.113.4", port: 8443, pin: pin, token: token) }
    private var running: String {
        """
        relay-v1 amd64 252 running yes \(revision)
        {"version":"1.0.0","host":"203.0.113.4","port":8443,"turn_port":3478,"pin":"\(pin)","mbps":100,"online":2,"allocations":1,"rx":32,"tx":64,"dropped":0,"uptime":120,"blocked":[]}
        """
    }

    func testInspectionAndActionsRequireValidSettingsAndExpectedState() throws {
        let before = try Deployment.Inspection(empty)
        let after = try Deployment.Inspection(running)
        XCTAssertTrue(after.enabled)
        XCTAssertEqual(after.details?.turnPort, 3478)
        XCTAssertEqual(after.details?.online, 2)
        let settings = try Deployment.Settings(host: endpoint.host, port: endpoint.port, mbps: 100)
        let op = Deployment.Operation.install(settings)
        XCTAssertEqual(try op.arguments(after: before), ["install", "new", "amd64", endpoint.host, "8443", "3478", "100"])
        XCTAssertEqual(try op.response(.init(status: 0, output: running), after: before), .inspection(after))
        XCTAssertThrowsError(try op.arguments(after: after))
        XCTAssertThrowsError(try Deployment.Operation.uninstall.arguments(after: before))
        XCTAssertThrowsError(try Deployment.Operation.rate(0).arguments(after: after))
        XCTAssertEqual(try Deployment.Operation.restart.arguments(after: after), ["restart", revision])
        let stopped = try Deployment.Inspection(running.replacingOccurrences(of: "running", with: "stopped"))
        XCTAssertThrowsError(try Deployment.Operation.restart.arguments(after: stopped))
        XCTAssertThrowsError(try Deployment.Operation.restart.response(.init(status: 0, output: running.replacingOccurrences(of: "running", with: "stopped")), after: after))
        XCTAssertThrowsError(try Deployment.Operation.stop.response(.init(status: 0, output: running), after: after))
        XCTAssertThrowsError(try Deployment.Operation.uninstall.response(.init(status: 0, output: running), after: after))
        XCTAssertThrowsError(try Deployment.Operation.rate(555).response(.init(status: 0, output: running), after: after))
        XCTAssertThrowsError(try Deployment.Operation.update.response(.init(status: 0, output: running.replacingOccurrences(of: pin, with: device)), after: after))
        for address in ["127.0.0.1", "10.0.0.1", "100.64.0.3", "203.0.113.4\n", "203.0.113.4; echo hello", "relay.example"] {
            XCTAssertThrowsError(try Deployment.Settings(host: address, port: 8443, mbps: 1))
        }
        for port in [0, 22, 3478, 65536] {
            XCTAssertThrowsError(try Deployment.Settings(host: endpoint.host, port: port, mbps: 100))
        }
    }

    func testAdministrativeCommandsAreBoundToTheCheckedRelayAndDevice() throws {
        let after = try Deployment.Inspection(running)
        var server = Server(name: "Test", host: "admin.example", user: "admin", credentialID: UUID())
        let credential = SSHCredential(id: server.credentialID, serverID: server.id, authentication: .agent)
        let login = try Deployment.Login(server: server, credential: credential)
        let check = Deployment.Check(login: login, hostID: "ssh-key", inspection: after)
        XCTAssertTrue(check.manages(endpoint, serverID: server.id))
        XCTAssertFalse(check.manages(endpoint, serverID: UUID()))
        XCTAssertFalse(check.manages(.init(host: endpoint.host, port: endpoint.port, pin: device, token: token), serverID: server.id))
        XCTAssertThrowsError(try check.authorize(login, verifiedHostID: "different-key"))
        server.host = "elsewhere.example"
        XCTAssertThrowsError(try check.authorize(.init(server: server, credential: credential), verifiedHostID: "ssh-key"))
        server.jumpHostID = UUID()
        XCTAssertThrowsError(try Deployment.Login(server: server, credential: credential))
        server.jumpHostID = nil
        server.host = "-F"
        XCTAssertThrowsError(try Deployment.Login(server: server, credential: credential))
        let op = Deployment.Operation.access(deviceID: device, blocked: true)
        XCTAssertEqual(try op.arguments(after: after), ["block", revision, device])
        XCTAssertThrowsError(try Deployment.Operation.access(deviceID: "invalid", blocked: true).arguments(after: after))
        XCTAssertThrowsError(try op.response(.init(status: 0, output: running), after: after))
        let blocked = running.replacingOccurrences(of: "[]", with: "[\"\(device)\"]")
        XCTAssertEqual(try op.response(.init(status: 0, output: blocked), after: after), .inspection(try Deployment.Inspection(blocked)))
    }

    func testNoRawOutputOrCredentialsInDiagnosticsAndLogs() throws {
        let checked = try Deployment.Inspection(running)
        let secrets = String(decoding: try JSONEncoder().encode(endpoint), as: UTF8.self)
        let info = Deployment.Operation.info
        XCTAssertEqual(try info.response(.init(status: 0, output: secrets), after: checked), .endpoint(endpoint))
        for status: Int32 in [0, 1, 67, 68, 69, 70, 71, 72, 73, 74, 75, 255] {
            let output = secrets.replacingOccurrences(of: pin, with: device)
            XCTAssertThrowsError(try info.response(.init(status: status, output: output), after: checked)) {
                XCTAssertFalse($0.localizedDescription.contains(self.token))
            }
        }
        let logs = """
        \(secrets)
        {"event":"started"}
        {"event":"joined","secret":"\(token)"}
        {"event":"\(token)"}
        {"event":"stopped"}
        """
        XCTAssertEqual(try Deployment.Operation.logs.response(.init(status: 0, output: logs), after: checked),
                       .logs(["服务启动", "服务停止"]))
        for invalid in [empty + secrets, running + "\n" + token, running.replacingOccurrences(of: "1.0.0", with: token),
                        running.replacingOccurrences(of: revision, with: "bad"), running.replacingOccurrences(of: "amd64", with: "armv7")] {
            XCTAssertThrowsError(try Deployment.Inspection(invalid))
        }
    }

    func testPackagingAndDigestValidation() async throws {
        let data = Data("fixture".utf8)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertNoThrow(try Deployment.Archive(data: data, sidecar: "\(digest)  fixture\n"))
        XCTAssertThrowsError(try Deployment.Archive(data: data + Data([0]), sidecar: digest))
        XCTAssertThrowsError(try Deployment.Archive(data: data, sidecar: digest + "\nsecond"))
        for arch in ["amd64", "arm64"] {
            let checked = try Deployment.Inspection(running.replacingOccurrences(of: "amd64", with: arch))
            let request = try await Deployment.Invocation.prepare(.update, after: checked)
            XCTAssertEqual(Array(request.input.prefix(2)), [0x1f, 0x8b])
            XCTAssertTrue(request.command.contains("sha256sum"))
            XCTAssertTrue(request.command.contains("sudo -n"))
            XCTAssertTrue(request.command.contains(revision))
            XCTAssertFalse(request.command.contains(token))
        }
    }

    func testVerifiedMasterOnlyAndNoSSHPrivateKeyInCommand() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let knownHosts = root.appending(path: "known_hosts")
        let server = Server(name: "Test", host: "admin.example", user: "admin", credentialID: UUID())
        let credential = SSHCredential(id: server.credentialID, serverID: server.id, authentication: .sshKey, keyPath: "/fake/key")
        let line = "admin.example ssh-ed25519 fixture\n"
        try Data(line.utf8).write(to: knownHosts)
        var requests = 0
        let transport = SFTPTransport(knownHostsURL: knownHosts, password: { _ in throw RemoteFileError.noServer }) { [empty] exe, args, input, _, _ in
            if exe == "/usr/bin/ssh-keyscan" { return .init(status: 0, output: line) }
            if exe == "/usr/bin/sftp" || args.contains("-O") { return .init(status: 0, output: "") }
            requests += 1
            XCTAssertEqual(exe, "/usr/bin/ssh")
            XCTAssertTrue(args.contains("-S"))
            XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
            XCTAssertTrue(args.contains("ProxyCommand=/usr/bin/false"))
            XCTAssertTrue(args.contains("BatchMode=yes"))
            XCTAssertFalse(args.contains(credential.keyPath))
            XCTAssertTrue(args.last?.contains("'inspect'") == true)
            XCTAssertTrue(String(decoding: input ?? Data(), as: UTF8.self).hasPrefix("#!/bin/sh"))
            return .init(status: 0, output: empty)
        }
        let service = RemoteFileService(transport: transport)
        _ = try await service.connect(server: server, credential: credential)
        let hostID = try XCTUnwrap(service.verifiedTransferHostID)
        do {
            _ = try await service.performRelayOperation(.inspect, after: nil, on: server, verifiedHostID: "different")
            XCTFail("Unexpectedly accepted a different SSH identity")
        } catch { XCTAssertTrue(error is MacLinkError) }
        XCTAssertEqual(requests, 0)
        let result = try await service.performRelayOperation(.inspect, after: nil, on: server, verifiedHostID: hostID)
        XCTAssertEqual(result, .inspection(try Deployment.Inspection(empty)))
        XCTAssertEqual(requests, 1)
        await service.disconnectAndWait()?.value
    }
}
