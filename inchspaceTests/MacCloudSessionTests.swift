import CryptoKit
import Foundation
import XCTest
@testable import inchspace

/// Separate local state and in-memory identities, with temporary directories
/// standing in for Drive. No personal account, keychain or listener.
@MainActor
final class MacCloudSessionTests: XCTestCase {
    private nonisolated final class Account: @unchecked Sendable {
        private let lock = NSLock()
        private var tag = "local-b"
        func current() -> String { lock.withLock { tag } }
        func change(_ value: String) { lock.withLock { tag = value } }
    }

    private struct Pair {
        let first: MacCloudIdentity
        let second: MacCloudIdentity
        let account = Account()
        let aDrive: MacCloudDrive
        let bDrive: MacCloudDrive
        let aFolder: URL
        let bFolder: URL

        init(root: URL) throws {
            first = try MacCloudIdentity()
            second = try MacCloudIdentity()
            let drive = root.appending(path: "Cloud")
            aDrive = MacCloudDrive(root: drive, account: "local-a", privateRoot: root.appending(path: "A"), current: { "local-a" })
            bDrive = MacCloudDrive(root: drive, account: "local-b", privateRoot: root.appending(path: "B"), current: { [account] in account.current() })
            aFolder = root.appending(path: "办公资料")
            bFolder = root.appending(path: "家中共享")
            for folder in [aFolder, bFolder] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        }

        func a(direct: MacCloudSession.Direct? = nil) -> MacCloudSession {
            MacCloudSession(identity: first, drive: aDrive, name: "Office", localHost: "Office.LOCAL.", direct: direct)
        }
        func b() -> MacCloudSession { MacCloudSession(identity: second, drive: bDrive, name: "Home") }

        func connect(_ a: MacCloudSession, _ b: MacCloudSession) async throws -> (MacCloudPeer, MacCloudPeer) {
            let initial = try await a.start()
            XCTAssertTrue(initial.peers.isEmpty)
            let bSnapshot = try await b.start()
            let aSnapshot = try await a.poll()
            XCTAssertEqual(aSnapshot.peers.map(\.keys), [second.keys])
            XCTAssertEqual(bSnapshot.peers.map(\.keys), [first.keys])
            let office = try XCTUnwrap(bSnapshot.peers.first), home = try XCTUnwrap(aSnapshot.peers.first)
            XCTAssertTrue(office.shares.isEmpty && home.shares.isEmpty)
            _ = try await a.share(aFolder, writable: false, with: home)
            _ = try await b.share(bFolder, writable: true, with: office)
            let aPeers = try await a.poll().peers, bPeers = try await b.poll().peers
            return (try XCTUnwrap(bPeers.first), try XCTUnwrap(aPeers.first))
        }
    }

    private func fixture() throws -> Pair {
        let root = URL(fileURLWithPath: "/private/tmp/MacCloudSession-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try Pair(root: root)
    }

    private func pendingRequest(in drive: MacCloudDrive, addressedTo id: String) async throws -> Data {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let name = try drive.names().first(where: { $0.hasPrefix(id + "_") && $0.hasSuffix(".inchreq") }),
               let wire = try drive.read(name, limit: MacCloudPacket.maxSize) { return wire }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw MacLinkError("Expected a pending request in the temporary Drive")
    }

    private func relay(_ request: MacFileRequest, from sender: MacCloudSession, to recipient: MacCloudSession,
                       peer: MacCloudPeer, drive: MacCloudDrive) async throws -> MacFileReply {
        let sending = Task { try await sender.send(request, to: peer, timeout: .seconds(5)) }
        defer { sending.cancel() }
        _ = try await pendingRequest(in: drive, addressedTo: peer.id)
        _ = try await recipient.poll()
        let response = try await sending.value
        XCTAssertNil(response.error)
        XCTAssertTrue(try drive.names().allSatisfy { $0.hasSuffix(".inchpeer") })
        return response
    }

    private func directCall(_ request: MacFileRequest, id: UUID, from sender: MacCloudIdentity,
                            to recipient: MacCloudSession, target: MacPeerKeys) async throws -> MacFileReply {
        let wire = try sender.seal(MacCloudCall(issued: Date(), request: request), kind: .call, to: target, id: id)
        let response = await recipient.respond(to: wire)
        let answer = try XCTUnwrap(response)
        return try sender.open(MacFileReply.self, packet: MacCloudPacket.decode(answer), kind: .reply,
                               from: target, id: id)
    }

    private func query(_ request: MacFileRequest, id: UUID, original: Date = Date(),
                       from sender: MacCloudIdentity, to recipient: MacCloudSession,
                       target: MacPeerKeys) async throws -> MacOperationStatus {
        let value = MacOperationQuery(issued: Date(), originalIssued: original, request: request)
        let wire = try sender.seal(value, kind: .operationQuery, to: target, id: id)
        let response = await recipient.respond(to: wire)
        let answer = try XCTUnwrap(response)
        return try sender.open(MacOperationStatus.self, packet: MacCloudPacket.decode(answer),
                               kind: .operationStatus, from: target, id: id)
    }

    func testMutualDiscoveryPublishesOnlyTheOtherMacsGrantsAndRelaysInBothDirections() async throws {
        let pair = try fixture(), a = pair.a(), b = pair.b()
        let (office, home) = try await pair.connect(a, b)
        let readOnly = try XCTUnwrap(office.shares.first), writable = try XCTUnwrap(home.shares.first)
        XCTAssertEqual(office.localHost, "office.local")
        XCTAssertNil(home.localHost)
        XCTAssertEqual(office.shares.map(\.name), [pair.aFolder.lastPathComponent])
        XCTAssertEqual(home.shares.map(\.name), [pair.bFolder.lastPathComponent])
        XCTAssertFalse(readOnly.writable)
        XCTAssertTrue(writable.writable)
        let bytes = Data(UInt8.min...UInt8.max)
        try bytes.write(to: pair.aFolder.appending(path: "草稿.bin"))
        let list = try await relay(.init(action: .list, shareID: readOnly.id), from: b, to: a, peer: office, drive: pair.aDrive)
        let entry = try XCTUnwrap(list.entries.first)
        let download = MacFileRequest(action: .download, shareID: readOnly.id, path: [entry.name], revision: entry.revision)
        let copy = try await relay(download, from: b, to: a, peer: office, drive: pair.aDrive)
        XCTAssertEqual(copy.data, bytes)
        let upload = MacFileRequest(action: .upload, shareID: writable.id, name: "副本.bin", data: bytes)
        _ = try await relay(upload, from: a, to: b, peer: home, drive: pair.bDrive)
        XCTAssertEqual(try Data(contentsOf: pair.bFolder.appending(path: "副本.bin")), bytes)
        let denied = MacFileRequest(action: .createFolder, shareID: readOnly.id, name: "不允许")
        do {
            _ = try await b.send(denied, to: office, timeout: .seconds(1))
            XCTFail("The client must refuse a write to a read-only share")
        } catch { XCTAssertTrue(error is MacLinkError) }
        // The recipient must also enforce the grant, regardless of client-side checks.
        let id = UUID()
        let wire = try pair.second.seal(MacCloudCall(issued: Date(), request: denied), kind: .call, to: office.keys, id: id)
        let answer = await a.respond(to: wire)
        let packet = try MacCloudPacket.decode(XCTUnwrap(answer))
        let refused = try pair.second.open(MacFileReply.self, packet: packet, kind: .reply, from: office.keys, id: id)
        XCTAssertNotNil(refused.error)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pair.aFolder.path), [entry.name])
    }

    func testIndependentDrivesDiscoverAndTransferBothWaysWithDelayedFileDelivery() async throws {
        // Use one endpoint from each fixture so even their Drive roots are independent.
        let officeMac = try fixture(), homeMac = try fixture()
        let a = officeMac.a(), b = homeMac.b()
        let aDrive = officeMac.aDrive, bDrive = homeMac.bDrive
        let initialA = try await a.start(), initialB = try await b.start()
        XCTAssertTrue(initialA.peers.isEmpty && initialB.peers.isEmpty)

        func deliver(_ name: String, from source: MacCloudDrive, to destination: MacCloudDrive) async throws {
            let bytes = try Data(contentsOf: source.root.appending(path: name))
            try await Task.sleep(for: .milliseconds(20))
            try bytes.write(to: destination.root.appending(path: name), options: .atomic)
        }

        let aFile = initialA.keys.id + ".inchpeer", bFile = initialB.keys.id + ".inchpeer"
        try await deliver(aFile, from: aDrive, to: bDrive)
        let seenByB = try await b.poll(), unseenByA = try await a.poll()
        XCTAssertEqual(seenByB.peers.map(\.keys), [initialA.keys])
        XCTAssertTrue(unseenByA.peers.isEmpty)
        try await deliver(bFile, from: bDrive, to: aDrive)
        let seenByA = try await a.poll()
        XCTAssertEqual(seenByA.peers.map(\.keys), [initialB.keys])
        _ = try await a.share(officeMac.aFolder, writable: false, with: XCTUnwrap(seenByA.peers.first))
        _ = try await b.share(homeMac.bFolder, writable: true, with: XCTUnwrap(seenByB.peers.first))
        let staleA = try await a.poll(), staleB = try await b.poll()
        XCTAssertEqual(staleA.peers.first?.shares, [])
        XCTAssertEqual(staleB.peers.first?.shares, [])
        try await deliver(bFile, from: bDrive, to: aDrive)
        try await deliver(aFile, from: aDrive, to: bDrive)
        let refreshedA = try await a.poll(), refreshedB = try await b.poll()
        let home = try XCTUnwrap(refreshedA.peers.first), office = try XCTUnwrap(refreshedB.peers.first)
        let writable = try XCTUnwrap(home.shares.first), readOnly = try XCTUnwrap(office.shares.first)
        XCTAssertTrue(writable.writable)
        XCTAssertFalse(readOnly.writable)

        func exchange(_ request: MacFileRequest, from sender: MacCloudSession, via outbox: MacCloudDrive,
                      to peer: MacCloudPeer, at recipient: MacCloudSession, inbox: MacCloudDrive) async throws -> MacFileReply {
            let sending = Task { try await sender.send(request, to: peer, timeout: .seconds(5)) }
            defer { sending.cancel() }
            let wire = try await pendingRequest(in: outbox, addressedTo: peer.id)
            let packet = try MacCloudPacket.decode(wire)
            let query = peer.id + "_" + packet.id.uuidString + ".inchreq"
            let answer = packet.from + "_" + packet.id.uuidString + ".inchres"
            _ = try await recipient.poll()
            XCTAssertFalse(try inbox.names().contains(query))
            try await deliver(query, from: outbox, to: inbox)
            _ = try await recipient.poll()
            XCTAssertFalse(try inbox.names().contains(query))
            XCTAssertTrue(try outbox.names().contains(query))
            XCTAssertFalse(try outbox.names().contains(answer))
            try await deliver(answer, from: inbox, to: outbox)
            let reply = try await sending.value
            XCTAssertNil(reply.error)
            return reply
        }

        let bytes = Data(UInt8.min...UInt8.max)
        try bytes.write(to: officeMac.aFolder.appending(path: "原件.bin"))
        let listing = try await exchange(.init(action: .list, shareID: readOnly.id), from: b, via: bDrive,
                                         to: office, at: a, inbox: aDrive)
        let entry = try XCTUnwrap(listing.entries.first)
        let download = MacFileRequest(action: .download, shareID: readOnly.id, path: [entry.name], revision: entry.revision)
        let copy = try await exchange(download, from: b, via: bDrive, to: office, at: a, inbox: aDrive)
        XCTAssertEqual(copy.data, bytes)
        let upload = MacFileRequest(action: .upload, shareID: writable.id, name: "副本.bin", data: bytes)
        _ = try await exchange(upload, from: a, via: aDrive, to: home, at: b, inbox: bDrive)
        XCTAssertEqual(try Data(contentsOf: homeMac.bFolder.appending(path: "副本.bin")), bytes)
    }

    private actor LostReply {
        var request: Data?
        var result: Data?
        func apply(_ data: Data, to receiver: MacCloudSession) async throws -> Data {
            request = data
            result = await receiver.respond(to: data)
            throw MacLinkError("Simulated loss after delivery")
        }
    }

    func testDirectReplyLostThenCloudRetryAndRestartDoNotRepeatAnAppliedWrite() async throws {
        let pair = try fixture(), b = pair.b(), lost = LostReply()
        let a = pair.a { bytes, peer in
            XCTAssertEqual(peer, pair.second.keys.id)
            return try await lost.apply(bytes, to: b)
        }
        let (_, home) = try await pair.connect(a, b)
        let share = try XCTUnwrap(home.shares.first)
        let request = MacFileRequest(action: .createFolder, shareID: share.id, name: "一次")
        let sending = Task { try await a.send(request, to: home, timeout: .seconds(6)) }
        defer { sending.cancel() }
        let wire = try await pendingRequest(in: pair.bDrive, addressedTo: home.id)
        let original = await lost.request, result = await lost.result
        XCTAssertEqual(wire, original)
        XCTAssertNotNil(result)
        // Move the result away, so a repeat would succeed and visibly create a second folder.
        try FileManager.default.moveItem(at: pair.bFolder.appending(path: "一次"), to: pair.bFolder.appending(path: "保留"))
        await b.stop(withdraw: false)
        let restarted = pair.b()
        _ = try await restarted.start()
        let response = try await sending.value
        XCTAssertNil(response.error)
        let replay = await restarted.respond(to: wire)
        XCTAssertEqual(replay, result)
        let other = MacFileRequest(action: .createFolder, shareID: share.id, name: "第二个请求")
        let conflictingCall = try pair.first.seal(MacCloudCall(issued: Date(), request: other), kind: .call,
                                                   to: home.keys, id: MacCloudPacket.decode(wire).id)
        let refused = await restarted.respond(to: conflictingCall)
        let refusal = try pair.first.open(MacFileReply.self, packet: try MacCloudPacket.decode(XCTUnwrap(refused)),
                                          kind: .reply, from: home.keys, id: MacCloudPacket.decode(wire).id)
        XCTAssertNotNil(refusal.error)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pair.bFolder.path), ["保留"])
        XCTAssertTrue(try pair.bDrive.names().allSatisfy { $0.hasSuffix(".inchpeer") })
    }

    func testOfflineRevocationSurvivesAStaleAdvertisementAndRestart() async throws {
        let pair = try fixture(), a = pair.a(), b = pair.b()
        let (_, home) = try await pair.connect(a, b)
        let share = try XCTUnwrap(home.shares.first)
        let id = UUID(), request = MacFileRequest(action: .createFolder, shareID: share.id, name: "旧权限")
        let wire = try pair.first.seal(MacCloudCall(issued: Date(), request: request), kind: .call, to: home.keys, id: id)
        pair.account.change("different-account")
        do { _ = try await b.poll(); XCTFail("The previous account must be suspended") }
        catch { XCTAssertEqual(error.localizedDescription, MacCloudDrive.changed.localizedDescription) }
        let offline = await b.respond(to: wire)
        XCTAssertNil(offline)
        let revoked = try await b.revoke(share.id)
        XCTAssertTrue(revoked.grants.isEmpty)
        let old = try await a.poll()
        XCTAssertEqual(old.peers.first?.shares, [share])
        await b.stop(withdraw: false)
        pair.account.change("local-b")
        let restarted = pair.b()
        let snapshot = try await restarted.start()
        XCTAssertTrue(snapshot.grants.isEmpty)
        let answer = await restarted.respond(to: wire)
        let packet = try MacCloudPacket.decode(XCTUnwrap(answer))
        let denied = try pair.first.open(MacFileReply.self, packet: packet, kind: .reply, from: home.keys, id: id)
        XCTAssertNotNil(denied.error)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: pair.bFolder.path).isEmpty)
        let refreshed = try await a.poll()
        XCTAssertEqual(refreshed.peers.first?.shares, [])
        await restarted.stop(withdraw: true)
        let withdrawn = try await a.poll()
        XCTAssertTrue(withdrawn.peers.isEmpty)
    }

    func testSameNameDoesNotConveyPermissionsAndExpiredOrMisdirectedCallsAreIgnored() async throws {
        let pair = try fixture(), a = pair.a(), b = pair.b()
        let (office, home) = try await pair.connect(a, b)
        let third = try MacCloudIdentity()
        let message = try third.announce(name: office.name, at: Date(), grants: [])
        try pair.aDrive.publish(message, as: third.keys.id + ".inchpeer")
        let snapshot = try await b.poll()
        XCTAssertEqual(Set(snapshot.peers.map(\.keys.id)), Set([third.keys.id, office.id]))
        let share = try XCTUnwrap(home.shares.first)
        let request = MacFileRequest(action: .createFolder, shareID: share.id, name: "未授权")
        let id = UUID()
        let other = try third.seal(MacCloudCall(issued: Date(), request: request), kind: .call, to: home.keys, id: id)
        let answer = await b.respond(to: other)
        let refused = try third.open(MacFileReply.self, packet: MacCloudPacket.decode(XCTUnwrap(answer)), kind: .reply, from: home.keys, id: id)
        XCTAssertNotNil(refused.error)
        let original = try XCTUnwrap(pair.aDrive.read(home.id + ".inchpeer", limit: 256 * 1024))
        XCTAssertTrue(try third.peer(original, expectedID: home.id, now: Date()).shares.isEmpty)
        for (age, target) in [(TimeInterval(-180), home.keys), (120, home.keys), (0, third.keys)] {
            let call = MacCloudCall(issued: Date().addingTimeInterval(age), request: request)
            let sealed = try pair.first.seal(call, kind: .call, to: target, id: UUID())
            let ignored = await b.respond(to: sealed)
            XCTAssertNil(ignored)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: pair.bFolder.path).isEmpty)
    }

    func testCancelWhileRecipientIsOfflineRemovesTheUndeliveredRequest() async throws {
        let pair = try fixture(), a = pair.a(), b = pair.b()
        let (_, home) = try await pair.connect(a, b)
        let share = try XCTUnwrap(home.shares.first)
        await b.stop(withdraw: false)
        let request = MacFileRequest(action: .createFolder, shareID: share.id, name: "取消")
        let waiting = Task { try await a.send(request, to: home, timeout: .seconds(5)) }
        defer { waiting.cancel() }
        _ = try await pendingRequest(in: pair.bDrive, addressedTo: home.id)
        waiting.cancel()
        do { _ = try await waiting.value; XCTFail("Cancelled operation returned a result") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(try pair.bDrive.names().allSatisfy { $0.hasSuffix(".inchpeer") })
        _ = try await b.start()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: pair.bFolder.path).isEmpty)
    }

    func testPendingCloudPlaceholdersDoNotStarveLaterRequests() async throws {
        let pair = try fixture(), a = pair.a(), b = pair.b()
        let (_, home) = try await pair.connect(a, b)
        let share = try XCTUnwrap(home.shares.first)
        for index in 0..<8 {
            let placeholder = ".\(home.id)_00000000-0000-0000-0000-00000000000\(index).inchreq.icloud"
            try Data().write(to: pair.bDrive.root.appending(path: placeholder))
        }
        let id = try XCTUnwrap(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"))
        let request = MacFileRequest(action: .list, shareID: share.id)
        let call = try pair.first.seal(MacCloudCall(issued: Date(), request: request), kind: .call, to: home.keys, id: id)
        let query = home.id + "_" + id.uuidString + ".inchreq"
        let response = pair.first.keys.id + "_" + id.uuidString + ".inchres"
        try pair.aDrive.publish(call, as: query)
        _ = try await b.poll()
        _ = try await b.poll()
        let data = try XCTUnwrap(pair.aDrive.read(response, limit: MacCloudPacket.maxSize))
        let reply = try pair.first.open(MacFileReply.self, packet: MacCloudPacket.decode(data), kind: .reply, from: home.keys, id: id)
        XCTAssertEqual(reply, MacFileReply())
        XCTAssertNil(try pair.aDrive.read(query, limit: MacCloudPacket.maxSize))
    }

    func testOperationQueriesSurviveRestartRevocationAndRejectIdentityReuse() async throws {
        let pair = try fixture(), a = pair.a(), b = pair.b()
        let (_, home) = try await pair.connect(a, b)
        let share = try XCTUnwrap(home.shares.first)
        let completedID = UUID(), failedID = UUID(), pendingID = UUID(), unusedID = UUID()
        let completed = MacFileRequest(action: .createFolder, shareID: share.id, name: "已执行")
        let created = try await directCall(completed, id: completedID, from: pair.first,
                                           to: b, target: home.keys)
        XCTAssertNil(created.error)
        let executed = try await query(completed, id: completedID, from: pair.first,
                                       to: b, target: home.keys)
        XCTAssertEqual(executed.state, .executed)
        XCTAssertNil(executed.reply?.error)

        let duplicate = try await directCall(completed, id: failedID, from: pair.first,
                                             to: b, target: home.keys)
        XCTAssertNotNil(duplicate.error)
        let failed = try await query(completed, id: failedID, from: pair.first,
                                     to: b, target: home.keys)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNotNil(failed.reply?.error)

        let pending = MacFileRequest(action: .createFolder, shareID: share.id, name: "待核对")
        let applied = try await directCall(pending, id: pendingID, from: pair.first,
                                           to: b, target: home.keys)
        XCTAssertNil(applied.error)
        let never = try await query(.init(action: .createFolder, shareID: share.id, name: "未执行"),
                                    id: unusedID, from: pair.first, to: b, target: home.keys)
        XCTAssertEqual(never.state, .notExecuted)

        await b.stop(withdraw: false)
        let journalURL = pair.bDrive.privateRoot.appending(path: pair.second.keys.id + ".journal")
        var records = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: journalURL), options: [], format: nil)
                as? [String: [String: Any]])
        let key = pair.first.keys.id + pendingID.uuidString
        records[key]?.removeValue(forKey: "result")
        records[key]?.removeValue(forKey: "outcome")
        try PrivateFile.writeAtomically(
            PropertyListSerialization.data(fromPropertyList: records, format: .binary, options: 0), to: journalURL)

        let restarted = pair.b()
        _ = try await restarted.start()
        let afterRestart = try await query(completed, id: completedID, from: pair.first,
                                           to: restarted, target: home.keys)
        XCTAssertEqual(afterRestart.state, .executed)
        let pendingAfterRestart = try await query(pending, id: pendingID, from: pair.first,
                                                  to: restarted, target: home.keys)
        XCTAssertEqual(pendingAfterRestart.state, .unknown)
        let wrongIdentity = try await query(.init(action: .createFolder, shareID: share.id, name: "已变更"),
                                            id: completedID, from: pair.first,
                                            to: restarted, target: home.keys)
        XCTAssertEqual(wrongIdentity.state, .failed)
        XCTAssertNotNil(wrongIdentity.reply?.error)

        _ = try await restarted.revoke(share.id)
        let revoked = try await query(completed, id: completedID, from: pair.first,
                                      to: restarted, target: home.keys)
        XCTAssertEqual(revoked.state, .executed)
        XCTAssertNil(revoked.reply?.error)
    }

    func testChunkIdentityAndResultReplaySurviveRestartAndFinalCommit() async throws {
        let pair = try fixture(), a = pair.a(), b = pair.b()
        let (_, home) = try await pair.connect(a, b)
        let share = try XCTUnwrap(home.shares.first)
        try FileManager.default.createDirectory(at: pair.bFolder.appending(path: "其他目录"),
                                                withIntermediateDirectories: false)
        let operationID = UUID(), digest = Data(repeating: 0x42, count: 32)
        let total = Int64(MacFileRequest.maxBytes + 1)
        let full = Data(repeating: 0x61, count: MacFileChunk.bytes)
        let name = "幂等大文件.bin"
        func part(_ offset: Int64, _ bytes: Data) -> MacFileRequest {
            .init(action: .upload, shareID: share.id, name: name, data: bytes,
                  chunk: .init(offset: offset, total: total, digest: digest),
                  checksum: Data(SHA256.hash(data: bytes)), operationID: operationID)
        }
        let firstWire = part(0, full)
        let first = try await directCall(firstWire, id: operationID, from: pair.first,
                                         to: b, target: home.keys)
        XCTAssertEqual(first.received, Int64(full.count))
        var metadata = firstWire
        metadata.data = nil
        metadata.checksum = nil
        metadata.chunk = .init(offset: 0, total: total, digest: digest)
        let progress = try await query(metadata, id: operationID, original: Date().addingTimeInterval(-5),
                                       from: pair.first, to: b, target: home.keys)
        XCTAssertEqual(progress.state, .inProgress)
        XCTAssertEqual(progress.received, Int64(full.count))

        await b.stop(withdraw: false)
        let restarted = pair.b()
        _ = try await restarted.start()
        let resumed = try await query(metadata, id: operationID, original: Date().addingTimeInterval(-5),
                                      from: pair.first, to: restarted, target: home.keys)
        XCTAssertEqual(resumed.state, .inProgress)
        XCTAssertEqual(resumed.received, Int64(full.count))

        var changed = firstWire
        changed.path = ["其他目录"]
        let conflict = try await directCall(changed, id: operationID, from: pair.first,
                                            to: restarted, target: home.keys)
        XCTAssertNotNil(conflict.error)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(
            atPath: pair.bFolder.appending(path: "其他目录").path).isEmpty)
        let rejected = try await query(metadata, id: operationID, from: pair.first,
                                       to: restarted, target: home.keys)
        XCTAssertEqual(rejected.state, .inProgress)

        var offset = Int64(full.count)
        while offset < Int64(MacFileRequest.maxBytes) {
            let reply = try await directCall(part(offset, full), id: operationID, from: pair.first,
                                             to: restarted, target: home.keys)
            XCTAssertEqual(reply.received, offset + Int64(full.count))
            offset += Int64(full.count)
        }
        let tail = Data([0x7f])
        let final = try await directCall(part(offset, tail), id: operationID, from: pair.first,
                                         to: restarted, target: home.keys)
        XCTAssertEqual(final.received, total)
        let target = pair.bFolder.appending(path: name)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber,
                       NSNumber(value: total))
        XCTAssertEqual(try Data(contentsOf: target).prefix(full.count), full)
        XCTAssertLessThan(getxattr(target.path, "vip.lylab.inchspace.part", nil, 0, 0, 0), 0)

        let replay = try await directCall(firstWire, id: operationID, from: pair.first,
                                          to: restarted, target: home.keys)
        XCTAssertNil(replay.error)
        XCTAssertEqual(replay.received, total)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber,
                       NSNumber(value: total))
        let finalQuery = try await query(metadata, id: operationID, original: Date().addingTimeInterval(-5),
                                         from: pair.first, to: restarted, target: home.keys)
        XCTAssertEqual(finalQuery.state, .executed)
        XCTAssertEqual(finalQuery.received, total)
    }
}
