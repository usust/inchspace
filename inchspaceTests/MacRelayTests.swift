import Foundation
import XCTest
@testable import inchspace

@MainActor final class MacRelayTests: XCTestCase {
    private let endpoint = MacRelayEndpoint(host: "203.0.113.8", port: 8443, pin: String(repeating: "aa", count: 32),
                                            token: String(repeating: "17", count: 32))
    private func base() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/MacRelaySettings-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func fixture(_ root: URL, _ id: String, _ identity: MacCloudIdentity,
                         direct: MacCloudSession.Direct? = nil, assist: MacCloudSession.Assist? = nil) -> MacCloudSession {
        let drive = MacCloudDrive(root: root.appending(path: "Drive"), account: id, privateRoot: root.appending(path: id), current: { id })
        return MacCloudSession(identity: identity, drive: drive, name: id, direct: direct, assist: assist)
    }

    func testDeployBeforePeerDiscoveryPerDeviceCredentialsAndAccountBoundRestart() async throws {
        let root = try base(), a = try MacCloudIdentity(), b = try MacCloudIdentity(), c = try MacCloudIdentity()
        let first = fixture(root, "A", a), second = fixture(root, "B", b), third = fixture(root, "C", c)
        let serverID = UUID()
        _ = try await first.start()
        _ = try await first.deploy(endpoint, serverID: serverID)
        let early = try await second.start()
        XCTAssertNil(early.relay.endpoint)
        _ = try await first.poll()
        let received = try await second.poll()
        XCTAssertEqual(received.relay.endpoint, try endpoint.credential(for: b.keys.id))
        XCTAssertEqual(received.relay.issuer, a.keys.id)
        XCTAssertNil(received.relay.serverID)
        XCTAssertNotEqual(received.relay.endpoint?.token, endpoint.token)
        XCTAssertTrue(received.grants.isEmpty)
        let another = try await third.start()
        XCTAssertNil(another.relay.endpoint)
        _ = try await first.poll()
        let other = try await third.poll()
        XCTAssertEqual(other.relay.endpoint, try endpoint.credential(for: c.keys.id))
        XCTAssertNotEqual(other.relay.endpoint?.token, received.relay.endpoint?.token)
        let settings = root.appending(path: "A/" + a.keys.id + ".relay")
        let announcement = root.appending(path: "Drive/" + a.keys.id + ".inchpeer")
        for file in [settings, announcement] {
            let data = try Data(contentsOf: file)
            for secret in [endpoint.host, endpoint.pin, endpoint.token, try XCTUnwrap(received.relay.endpoint).token, serverID.uuidString] {
                XCTAssertNil(data.range(of: Data(secret.utf8)))
            }
        }
        await first.stop(withdraw: false)
        let restarted = fixture(root, "A", a)
        let restored = try await restarted.start()
        XCTAssertEqual(restored.relay.serverID, serverID)
        XCTAssertEqual(restored.relay.endpoint, endpoint)
        _ = try await restarted.setBlocked(true, peerID: b.keys.id, onServer: true)
        let revoked = try await second.poll(), otherStillValid = try await third.poll()
        XCTAssertNil(revoked.relay.endpoint)
        XCTAssertEqual(otherStillValid.relay.endpoint, other.relay.endpoint)
        _ = try await restarted.setBlocked(false, peerID: b.keys.id, onServer: true)
        let reissued = try await second.poll()
        XCTAssertEqual(reissued.relay.endpoint, received.relay.endpoint)
        _ = try await restarted.deploy(nil, serverID: nil)
        let removed = try await second.poll()
        XCTAssertNil(removed.relay.endpoint)
    }

    func testOnlyLANAndForcedRelayNeverWriteFilesOrAssistanceToCloud() async throws {
        let root = try base(), a = try MacCloudIdentity(), b = try MacCloudIdentity()
        let first = fixture(root, "A", a), second = fixture(root, "B", b)
        _ = try await first.start()
        let other = try await second.start()
        let folder = root.appending(path: "Shared")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try await second.share(folder, writable: true, with: XCTUnwrap(other.peers.first))
        let initial = try await first.poll()
        let remote = try XCTUnwrap(initial.peers.first), share = try XCTUnwrap(remote.shares.first)
        for mode in [MacRelayMode.local, .relay] {
            if mode == .relay { _ = try await first.deploy(endpoint, serverID: UUID()) }
            _ = try await first.setMode(mode)
            let request = MacFileRequest(action: .createFolder, shareID: share.id, name: "未发送")
            do { _ = try await first.send(request, to: remote, timeout: .milliseconds(50)); XCTFail("Expected no live route") }
            catch let error as MacLinkError {
                XCTAssertEqual(error.code, mode == .local ? .localOnly : .forcedRelay)
                XCTAssertTrue(error.message.contains("连接"))
            }
            do { _ = try await first.assistRequest(Data([5]), to: remote); XCTFail("Expected no real-time screen route") }
            catch { XCTAssertTrue(error is MacLinkError) }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Drive").path)
                .allSatisfy { $0.hasSuffix(".inchpeer") })
        }
    }

    func testAuthenticatedAssistIsIndependentOfFileGrantsAndReplaysAreIgnored() async throws {
        let root = try base(), a = try MacCloudIdentity(), b = try MacCloudIdentity()
        let second = fixture(root, "B", b, assist: { data, peer in
            XCTAssertEqual(peer.keys, a.keys)
            return data + Data([99])
        })
        let first = fixture(root, "A", a, direct: { data, peer in
            XCTAssertEqual(peer, b.keys.id)
            let mismatch = await second.respondLive(data, via: b.keys.id)
            XCTAssertNil(mismatch)
            let answer = await second.respondLive(data, via: nil)
            let replay = await second.respondLive(data, via: nil)
            XCTAssertNil(replay)
            return try XCTUnwrap(answer)
        })
        _ = try await first.start()
        _ = try await second.start()
        let state = try await first.poll()
        let result = try await first.assistRequest(Data([1]), to: XCTUnwrap(state.peers.first))
        XCTAssertEqual(result, Data([1, 99]))
    }

    func testEndpointValidationDoesNotAcceptLocalOrMalformedTargets() throws {
        XCTAssertEqual(try endpoint.validated(), endpoint)
        for address in ["hostname", "01.2.3.4", "127.0.0.1", "10.0.0.4", "192.168.0.5", "169.254.1.1", "::1", "203.0.113.5/x"] {
            XCTAssertThrowsError(try MacRelayEndpoint(host: address, port: 8443, pin: endpoint.pin, token: endpoint.token).validated())
        }
        XCTAssertThrowsError(try MacRelayEndpoint(host: endpoint.host, port: 3478, pin: endpoint.pin, token: endpoint.token).validated())
        XCTAssertThrowsError(try endpoint.credential(for: "wrong"))
    }
}
