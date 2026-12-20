import XCTest
@testable import inchspace

@MainActor
final class TransferRecoveryStoreTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var directory: URL { root.appending(path: "queue") }
    private var store: TransferRecoveryStore { TransferRecoveryStore(directory: directory) }
    private let server = Server(name: "Development", host: "local.test", user: "dev", credentialID: UUID(), notes: "not part of a transfer")
    private var route: TransferRoute { TransferRoute(server: server, gateway: nil, hostID: String(repeating: "b", count: 64)) }

    private func makePlan() throws -> SFTPResumePlan {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { [root] in try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: UUID().uuidString)
        try Data("this text is not part of the checkpoint".utf8).write(to: file)
        let item = try LocalFileService().item(at: file)
        return try XCTUnwrap(RemoteFileService().resumePlan(for: item, direction: .upload, destination: "/target/\(item.name)"))
    }

    @discardableResult
    private func enqueue(_ plan: SFTPResumePlan, into queue: TransferManager, generation: UUID,
                         operation: @escaping @MainActor (CancellableProcess) async throws -> Void) -> UUID {
        let snapshot = plan.snapshot
        return queue.enqueue(direction: .upload, source: snapshot.source.path, destination: snapshot.destination,
                             totalBytes: snapshot.source.size, connectionGeneration: generation, serverName: server.name,
                             resumePlan: plan, route: route, progressSize: { 0 }, operation: operation)
    }

    func testPrivatePerJobMetadataAndIsolatedDamage() throws {
        let plan = try makePlan()
        let original = TransferRecord(id: UUID(), route: route, serverName: server.name, plan: plan.snapshot)
        try store.save(original)
        let file = directory.appending(path: original.id.uuidString + ".plist")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int, 0o700)
        let data = try Data(contentsOf: file)
        let object = try PropertyListSerialization.propertyList(from: data, format: nil)
        let xml = try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
        let text = String(decoding: xml, as: UTF8.self)
        for excluded in [server.credentialID.uuidString, server.notes, "this text is not part of the checkpoint", "password", "keyBookmark"] {
            XCTAssertFalse(text.contains(excluded))
        }
        try Data("corrupt".utf8).write(to: directory.appending(path: "truncated.plist"))
        try data.write(to: directory.appending(path: UUID().uuidString + ".plist"))
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "alias.plist"), withDestinationURL: file)
        let loaded = try store.load()
        XCTAssertEqual(loaded.invalid, 3)
        XCTAssertEqual(loaded.records.map(\.id), [original.id])
        XCTAssertEqual(loaded.records.first?.plan, plan.snapshot)
        let queue = TransferManager(recoveryDirectory: directory)
        XCTAssertNotNil(queue.recoveryWarning)
        XCTAssertEqual(queue.transfers.map(\.id), [original.id])
        queue.clearCompleted()
        XCTAssertTrue(try XCTUnwrap(queue.transfers.first).awaitingConnection)
        queue.cancel(original.id)
        XCTAssertTrue(try store.load().records.isEmpty)
    }

    func testInterruptedPublicationCannotBeRetriedOrMistakenForAPartialTransfer() async throws {
        let queue = TransferManager(recoveryDirectory: directory)
        let generation = UUID()
        let entered = expectation(description: "rename started")
        var finish: CheckedContinuation<Void, Never>?
        defer { finish?.resume() }
        let id = enqueue(try makePlan(), into: queue, generation: generation) { token in
            try token.beginPublishing()
            await withCheckedContinuation { finish = $0; entered.fulfill() }
        }
        await fulfillment(of: [entered], timeout: 2)
        let restarted = TransferManager(recoveryDirectory: directory)
        let row = try XCTUnwrap(restarted.transfers.first)
        XCTAssertEqual(row.id, id)
        XCTAssertEqual(row.state, .failed)
        XCTAssertTrue(row.error?.contains(row.destination) == true)
        XCTAssertFalse(row.awaitingConnection || row.canCancel || row.canResume || restarted.canRetry(id))
        restarted.restoreTransfers(for: route) { _ in XCTFail("A rename result cannot be inferred after restart") }
        let pending = queue.invalidate(connectionGeneration: generation, preservingTransfers: true)
        finish?.resume()
        finish = nil
        for task in pending { await task.value }
        XCTAssertEqual(queue.transfers.first?.state, .completed)
        XCTAssertTrue(try store.load().records.isEmpty)
    }

    func testSlowWriterDoesNotBlockOtherRowsAndAnOfflineCancellationCannotBindLater() async throws {
        let queue = TransferManager(recoveryDirectory: directory)
        let generation = UUID()
        let started = expectation(description: "old service still busy")
        var finish: CheckedContinuation<Void, Never>?
        defer { finish?.resume() }
        let busy = enqueue(try makePlan(), into: queue, generation: generation) { _ in
            await withCheckedContinuation { finish = $0; started.fulfill() }
        }
        await fulfillment(of: [started], timeout: 2)
        let ready = enqueue(try makePlan(), into: queue, generation: generation) { _ in XCTFail("should stay paused") }
        queue.pause(ready)
        let pending = queue.invalidate(connectionGeneration: generation, preservingTransfers: true)
        var rebound: [UUID] = []
        queue.restoreTransfers(for: route) { rebound.append($0.id) }
        XCTAssertEqual(rebound, [ready])
        queue.cancel(busy)
        finish?.resume()
        finish = nil
        for task in pending { await task.value }
        await Task.yield()
        XCTAssertEqual(rebound, [ready])
        XCTAssertEqual(try store.load().records.map(\.id), [ready])
    }

    func testChangingGatewayOrSwitchingToDirectLoginDoesNotMatchASavedRoute() {
        var gateway = Server(name: "Gateway", host: "jump.test", user: "proxy", credentialID: UUID())
        var target = server
        target.jumpHostID = gateway.id
        let saved = TransferRoute(server: target, gateway: gateway, hostID: route.hostID)
        target.name = "Renamed"
        XCTAssertEqual(saved.savedServer(in: [gateway, target])?.name, target.name)
        gateway.port = 2222
        XCTAssertNil(saved.savedServer(in: [gateway, target]))
        XCTAssertNotEqual(saved, TransferRoute(server: target, gateway: gateway, hostID: route.hostID))
        XCTAssertNil(saved.savedServer(in: [server]))
    }

    func testStorageFailureKeepsTheInMemoryRecordAndReportsIt() throws {
        let plan = try makePlan()
        try Data("unrelated file".utf8).write(to: directory)
        let queue = TransferManager(recoveryDirectory: directory)
        let generation = UUID()
        let id = enqueue(plan, into: queue, generation: generation) { _ in XCTFail("not dispatched") }
        queue.invalidate(connectionGeneration: generation, preservingTransfers: true)
        XCTAssertNotNil(queue.recoveryWarning)
        XCTAssertTrue(try XCTUnwrap(queue.transfers.first).awaitingConnection)
        XCTAssertEqual(queue.record(for: id)?.plan, plan.snapshot)
        XCTAssertEqual(try String(contentsOf: directory, encoding: .utf8), "unrelated file")
    }

    func testRetryWaitsForCancellationCleanupAndSurvivesImmediateDisconnect() async throws {
        let queue = TransferManager(recoveryDirectory: directory)
        let generation = UUID()
        let started = expectation(description: "writer running")
        var finish: CheckedContinuation<Void, Never>?
        defer { finish?.resume() }
        let id = enqueue(try makePlan(), into: queue, generation: generation) { _ in
            await withCheckedContinuation { finish = $0; started.fulfill() }
        }
        await fulfillment(of: [started], timeout: 2)
        queue.cancel(id)
        XCTAssertFalse(queue.canRetry(id))
        queue.retry(id)
        XCTAssertEqual(queue.transfers.first?.state, .cancelled)
        XCTAssertNil(queue.record(for: id))

        finish?.resume()
        finish = nil
        let deadline = ContinuousClock.now + .seconds(2)
        while queue.isDraining && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(queue.canRetry(id))
        queue.retry(id)
        queue.invalidate(connectionGeneration: generation, preservingTransfers: true)
        let restarted = TransferManager(recoveryDirectory: directory)
        XCTAssertEqual(restarted.record(for: id)?.phase, .automatic)
        XCTAssertTrue(try XCTUnwrap(restarted.transfers.first).awaitingConnection)
    }

    func testCancellationErrorWithoutExplicitCancellationKeepsPausedCheckpoint() async throws {
        let queue = TransferManager(recoveryDirectory: directory)
        let ended = expectation(description: "failure reported")
        queue.onTransferEnded = { _ in ended.fulfill() }
        let id = enqueue(try makePlan(), into: queue, generation: UUID()) { _ in throw CancellationError() }
        await fulfillment(of: [ended], timeout: 2)
        XCTAssertEqual(queue.transfers.first?.state, .failed)
        XCTAssertTrue(queue.canRetry(id))
        XCTAssertEqual(queue.record(for: id)?.phase, .paused)
        XCTAssertEqual(TransferManager(recoveryDirectory: directory).record(for: id)?.phase, .paused)
    }

    func testThreeDrainingWritersDoNotBlockANewConnection() async throws {
        let queue = TransferManager(recoveryDirectory: directory)
        let generation = UUID()
        let started = expectation(description: "all old writers running")
        started.expectedFulfillmentCount = 3
        var writers: [CheckedContinuation<Void, Never>] = []
        defer { for writer in writers { writer.resume() } }
        for _ in 0..<3 {
            enqueue(try makePlan(), into: queue, generation: generation) { _ in
                await withCheckedContinuation { writers.append($0); started.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let pending = queue.invalidate(connectionGeneration: generation, preservingTransfers: true)
        XCTAssertEqual(pending.count, 3)
        let ended = expectation(description: "new transfer completed before old writers returned")
        queue.onTransferEnded = { _ in ended.fulfill() }
        let fresh = enqueue(try makePlan(), into: queue, generation: UUID()) { _ in }
        await fulfillment(of: [ended], timeout: 2)
        XCTAssertEqual(queue.transfers.first { $0.id == fresh }?.state, .completed)

        for writer in writers { writer.resume() }
        writers.removeAll()
        for task in pending { await task.value }
        XCTAssertEqual(queue.transfers.filter(\.awaitingConnection).count, 3)
    }
}
