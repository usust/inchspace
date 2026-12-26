import Foundation
import XCTest
@testable import inchspace

@MainActor final class MacRouteBehaviorTests: XCTestCase {
    private struct Pair {
        let a: MacCloudSession
        let b: MacCloudSession
        let aIdentity: MacCloudIdentity
        let bIdentity: MacCloudIdentity
        let drive: MacCloudDrive
    }

    private let endpoint = MacRelayEndpoint(host: "203.0.113.8", port: 8443,
                                            pin: String(repeating: "aa", count: 32),
                                            token: String(repeating: "17", count: 32))

    private nonisolated final class InvocationCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private func root() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/MacRouteBehavior-" + UUID().uuidString,
                      isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func pair(directA: MacCloudSession.Direct? = nil) throws -> Pair {
        let root = try root()
        let drive = root.appending(path: "Drive")
        let aDrive = MacCloudDrive(root: drive, account: "local-a",
                                   privateRoot: root.appending(path: "A"), current: { "local-a" })
        let bDrive = MacCloudDrive(root: drive, account: "local-b",
                                   privateRoot: root.appending(path: "B"), current: { "local-b" })
        let aIdentity = try MacCloudIdentity(), bIdentity = try MacCloudIdentity()
        let a = MacCloudSession(identity: aIdentity, drive: aDrive,
                                name: "Office", direct: directA)
        let b = MacCloudSession(identity: bIdentity, drive: bDrive, name: "Home")
        return Pair(a: a, b: b, aIdentity: aIdentity, bIdentity: bIdentity, drive: aDrive)
    }

    private func connect(_ pair: Pair) async throws -> (MacCloudPeer, MacCloudPeer) {
        _ = try await pair.a.start()
        _ = try await pair.b.start()
        let fromA = try await pair.a.poll()
        let fromB = try await pair.b.poll()
        return (try XCTUnwrap(fromA.peers.first), try XCTUnwrap(fromB.peers.first))
    }

    private func expect(_ code: MacLinkError.Code,
                        operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected MacLinkError(\(code.rawValue))")
        } catch let error as MacLinkError {
            XCTAssertEqual(error.code, code, error.message)
            XCTAssertFalse(error.message.isEmpty)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func assertNoTransportFiles(in root: URL) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(names.allSatisfy {
            !$0.hasSuffix(".inchreq") && !$0.hasSuffix(".inchqry")
                && !$0.hasSuffix(".inchsts") && !$0.hasSuffix(".inchres")
        }, "\(names)")
    }

    private func pendingRequest(in drive: MacCloudDrive, addressedTo id: String) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let name = try drive.names().first(where: {
                $0.hasPrefix(id + "_") && $0.hasSuffix(".inchreq")
            }) {
                return name
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw MacLinkError("请求未写入测试云盘。")
    }

    private func waitForInvocation(_ counter: InvocationCounter) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while counter.count == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(counter.count, 1)
    }

    func testPeerModesAndBlocksReturnDistinctImmediateFailures() async throws {
        let pair = try pair()
        _ = try await connect(pair)
        defer {
            Task {
                await pair.a.stop(withdraw: false)
                await pair.b.stop(withdraw: false)
            }
        }

        _ = try await pair.b.setMode(.local)
        var snapshot = try await pair.a.poll()
        var peer = try XCTUnwrap(snapshot.peers.first)
        await expect(.peerLocalOnly) {
            _ = try await pair.a.assistRequest(Data([1]), to: peer)
        }

        _ = try await pair.b.deploy(endpoint, serverID: UUID())
        _ = try await pair.b.setMode(.relay)
        snapshot = try await pair.a.poll()
        peer = try XCTUnwrap(snapshot.peers.first)
        await expect(.forcedRelay) {
            _ = try await pair.a.assistRequest(Data([1]), to: peer)
        }

        _ = try await pair.a.setMode(.local)
        await expect(.routeConflict) {
            _ = try await pair.a.assistRequest(Data([1]), to: peer)
        }
        _ = try await pair.a.setMode(.automatic)

        _ = try await pair.b.setMode(.automatic)
        snapshot = try await pair.a.poll()
        peer = try XCTUnwrap(snapshot.peers.first)
        let aID = await pair.a.snapshot.keys.id
        _ = try await pair.b.setBlocked(true, peerID: aID)
        snapshot = try await pair.a.poll()
        peer = try XCTUnwrap(snapshot.peers.first)
        await expect(.blockedByPeer) {
            _ = try await pair.a.assistRequest(Data([1]), to: peer)
        }

        _ = try await pair.b.setBlocked(false, peerID: aID)
        snapshot = try await pair.a.poll()
        peer = try XCTUnwrap(snapshot.peers.first)
        let bID = await pair.b.snapshot.keys.id
        _ = try await pair.a.setBlocked(true, peerID: bID)
        await expect(.blockedLocally) {
            _ = try await pair.a.assistRequest(Data([1]), to: peer)
        }
        try assertNoTransportFiles(in: pair.drive.root)
    }

    func testRoutesDistinguishCloudDenialOfflineAndRelayAvailability() async throws {
        let root = try root()
        let drive = MacCloudDrive(root: root.appending(path: "Drive"), account: "local-a",
                                  privateRoot: root.appending(path: "A"), current: { "local-a" })
        let aIdentity = try MacCloudIdentity(), bIdentity = try MacCloudIdentity()
        try drive.prepare()
        func advertise(_ route: MacRouteAdvertisement, at date: Date = Date()) throws {
            let announcement = try bIdentity.announce(
                name: "Home", at: date, grants: [],
                routes: [(aIdentity.keys, route)])
            try drive.publish(announcement, as: bIdentity.keys.id + ".inchpeer")
        }

        try advertise(MacRouteAdvertisement(transports: [.local], mode: .automatic))
        let a = MacCloudSession(identity: aIdentity, drive: drive, name: "Office")
        var snapshot = try await a.start()
        defer { Task { await a.stop(withdraw: false) } }
        var peer = try XCTUnwrap(snapshot.peers.first)

        await expect(.cloudFallbackUnavailable) {
            _ = try await a.assistRequest(Data([1]), to: peer)
        }

        try advertise(MacRouteAdvertisement(transports: [.local, .cloud], mode: .automatic),
                      at: Date().addingTimeInterval(-300))
        snapshot = try await a.poll()
        peer = try XCTUnwrap(snapshot.peers.first)
        await expect(.peerOffline) {
            _ = try await a.assistRequest(Data([1]), to: peer)
        }

        try advertise(MacRouteAdvertisement(transports: [.local, .relay, .cloud],
                                            mode: .automatic, relayConfigured: false))
        snapshot = try await a.poll()
        peer = try XCTUnwrap(snapshot.peers.first)
        await expect(.relayUnavailable) {
            _ = try await a.assistRequest(Data([1]), to: peer)
        }

        let legacy = try bIdentity.announce(name: "Home", at: Date(), grants: [])
        try drive.publish(legacy, as: bIdentity.keys.id + ".inchpeer")
        snapshot = try await a.poll()
        peer = try XCTUnwrap(snapshot.peers.first)
        XCTAssertNil(peer.route)
        await expect(.relayUnavailable) {
            _ = try await a.assistRequest(Data([1]), to: peer)
        }
    }

    func testUniformDeadlineInterruptsAStalledDirectAttempt() async throws {
        let calls = InvocationCounter()
        let pair = try pair(directA: { _, _ in
            calls.increment()
            try await Task.sleep(for: .seconds(30))
            return Data()
        })
        let (_, bPeer) = try await connect(pair)
        defer {
            Task {
                await pair.a.stop(withdraw: false)
                await pair.b.stop(withdraw: false)
            }
        }
        let folder = try root().appending(path: "Shared")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try await pair.b.share(folder, writable: true, with: bPeer)
        let snapshot = try await pair.a.poll()
        let peer = try XCTUnwrap(snapshot.peers.first)
        let share = try XCTUnwrap(peer.shares.first)
        _ = try await pair.a.setMode(.local)

        let started = ContinuousClock.now
        await expect(.timeout) {
            _ = try await pair.a.send(.init(action: .list, shareID: share.id), to: peer,
                                      timeout: .milliseconds(800))
        }
        XCTAssertGreaterThanOrEqual(calls.count, 1)
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
    }

    func testCancellingAStalledAttemptLeavesNoFailureOrFallback() async throws {
        let calls = InvocationCounter()
        let pair = try pair(directA: { _, _ in
            calls.increment()
            try await Task.sleep(for: .seconds(30))
            return Data()
        })
        let (_, bPeer) = try await connect(pair)
        defer {
            Task {
                await pair.a.stop(withdraw: false)
                await pair.b.stop(withdraw: false)
            }
        }
        let folder = try root().appending(path: "Shared")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try await pair.b.share(folder, writable: true, with: bPeer)
        let snapshot = try await pair.a.poll()
        let peer = try XCTUnwrap(snapshot.peers.first)
        let share = try XCTUnwrap(peer.shares.first)
        _ = try await pair.a.setMode(.local)

        let sending = Task {
            try await pair.a.send(.init(action: .list, shareID: share.id), to: peer,
                                  timeout: .seconds(10))
        }
        try await waitForInvocation(calls)
        let started = ContinuousClock.now
        sending.cancel()
        do {
            _ = try await sending.value
            XCTFail("Cancelled send must not return a reply")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
        let diagnostics = await pair.a.snapshot.connections[peer.id]
        XCTAssertNil(diagnostics?.lastFailure)
        XCTAssertNil(diagnostics?.failureCode)
        try assertNoTransportFiles(in: pair.drive.root)
    }

    func testInvalidDirectResponseCannotWinAndCloudFallbackStillCompletes() async throws {
        let calls = InvocationCounter()
        let pair = try pair(directA: { _, _ in
            calls.increment()
            return Data("不是有效的加密回复".utf8)
        })
        let (_, bPeer) = try await connect(pair)
        defer {
            Task {
                await pair.a.stop(withdraw: false)
                await pair.b.stop(withdraw: false)
            }
        }
        let folder = try root().appending(path: "Shared")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try await pair.b.share(folder, writable: true, with: bPeer)
        let listing = try await pair.a.poll()
        let peer = try XCTUnwrap(listing.peers.first)
        let share = try XCTUnwrap(peer.shares.first)

        let sending = Task {
            try await pair.a.send(.init(action: .list, shareID: share.id), to: peer,
                                  timeout: .seconds(5))
        }
        defer { sending.cancel() }
        _ = try await pendingRequest(in: pair.drive, addressedTo: peer.id)
        _ = try await pair.b.poll()
        let reply = try await sending.value
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(reply.entries, [])
        let diagnostics = await pair.a.snapshot
        XCTAssertEqual(diagnostics.paths[peer.id], "iCloud 云盘")
        XCTAssertEqual(diagnostics.connections[peer.id]?.path, "iCloud 云盘")
        XCTAssertNil(diagnostics.connections[peer.id]?.lastFailure)
    }

    func testConnectionDiagnosticsPersistLocallyWithSanitizedFailures() async throws {
        let pair = try pair(directA: { _, _ in Data("无效回复".utf8) })
        let (_, bPeer) = try await connect(pair)
        defer {
            Task {
                await pair.a.stop(withdraw: false)
                await pair.b.stop(withdraw: false)
            }
        }
        let folder = try root().appending(path: "Shared")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try await pair.b.share(folder, writable: true, with: bPeer)
        let initial = try await pair.a.poll()
        let peer = try XCTUnwrap(initial.peers.first)
        let share = try XCTUnwrap(peer.shares.first)

        let sending = Task {
            try await pair.a.send(.init(action: .list, shareID: share.id), to: peer,
                                  timeout: .seconds(5))
        }
        defer { sending.cancel() }
        _ = try await pendingRequest(in: pair.drive, addressedTo: peer.id)
        _ = try await pair.b.poll()
        _ = try await sending.value

        let aID = await pair.a.snapshot.keys.id
        _ = try await pair.b.setBlocked(true, peerID: aID)
        let blocked = try await pair.a.poll()
        let blockedPeer = try XCTUnwrap(blocked.peers.first)
        await expect(.blockedByPeer) {
            _ = try await pair.a.assistRequest(Data([1]), to: blockedPeer)
        }
        let recorded = await pair.a.snapshot
        let record = try XCTUnwrap(recorded.connections[peer.id])
        XCTAssertEqual(record.path, "iCloud 云盘")
        XCTAssertNotNil(record.lastSuccess)
        XCTAssertEqual(record.failureCode, MacLinkError.Code.blockedByPeer.rawValue)
        XCTAssertEqual(record.failureReason,
                       MacLinkError.diagnosticReason(for: .blockedByPeer))
        await pair.a.stop(withdraw: false)

        let file = pair.drive.privateRoot.appending(path: aID + ".connections")
        let stored = try Data(contentsOf: file)
        for secret in [peer.id, pair.bIdentity.keys.shortID, "Home", "iCloud 云盘",
                       MacLinkError.diagnosticReason(for: .blockedByPeer)] {
            XCTAssertNil(stored.range(of: Data(secret.utf8)))
        }

        let restored = MacCloudSession(identity: pair.aIdentity, drive: pair.drive, name: "Office")
        let state = try await restored.start()
        defer { Task { await restored.stop(withdraw: false) } }
        let saved = try XCTUnwrap(state.connections[peer.id])
        XCTAssertEqual(saved.path, "iCloud 云盘")
        XCTAssertEqual(state.paths[peer.id], "iCloud 云盘")
        XCTAssertEqual(saved.failureCode, MacLinkError.Code.blockedByPeer.rawValue)
        XCTAssertEqual(saved.failureReason,
                       MacLinkError.diagnosticReason(for: .blockedByPeer))

        await restored.stop(withdraw: false)
        let injected = Dictionary(uniqueKeysWithValues: (0..<70).map { index in
            let date = Date(timeIntervalSince1970: Double(index))
            return ("old-\(index)", MacCloudConnectionRecord(
                path: "/private/secret-\(index)",
                lastSuccess: date,
                lastAttempt: date,
                lastFailure: date,
                failureCode: index == 69 ? MacLinkError.Code.blockedByPeer.rawValue
                                         : "secret-code-\(index)",
                failureReason: "secret-reason-\(index)"
            ))
        })
        let injectedPacket = try pair.aIdentity.seal(injected, kind: .diagnostics,
                                                      to: pair.aIdentity.keys, id: UUID())
        try PrivateFile.writeAtomically(injectedPacket, to: file)

        let bounded = MacCloudSession(identity: pair.aIdentity, drive: pair.drive, name: "Office")
        let boundedState = try await bounded.start()
        defer { Task { await bounded.stop(withdraw: false) } }
        XCTAssertEqual(boundedState.connections.count, 64)
        XCTAssertNil(boundedState.connections["old-0"])
        XCTAssertNotNil(boundedState.connections["old-6"])
        XCTAssertEqual(boundedState.connections["old-69"]?.failureCode,
                       MacLinkError.Code.blockedByPeer.rawValue)
        XCTAssertEqual(boundedState.connections["old-69"]?.failureReason,
                       MacLinkError.diagnosticReason(for: .blockedByPeer))
        for index in 6..<69 {
            let sanitized = try XCTUnwrap(boundedState.connections["old-\(index)"])
            XCTAssertEqual(sanitized.failureCode, MacLinkError.Code.general.rawValue)
            XCTAssertEqual(sanitized.failureReason,
                           MacLinkError.diagnosticReason(for: .general))
            XCTAssertFalse(sanitized.failureReason?.contains("secret-reason") ?? true)
        }
    }
}
