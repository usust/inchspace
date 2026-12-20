import XCTest
@testable import inchspace

@MainActor
final class TransferManagerTests: XCTestCase {
    private let queue = TransferManager()

    private func row(_ id: UUID) -> FileTransfer? { queue.transfers.first { $0.id == id } }

    private func wait(until ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw RemoteFileError.timeout
    }

    func testStartsOldestEligibleJobAndReservesEachDestination() {
        let serverA = UUID(), serverB = UUID()
        defer { queue.invalidate(connectionGeneration: serverA); queue.invalidate(connectionGeneration: serverB) }
        func enqueue(_ direction: TransferDirection, _ generation: UUID, _ path: String) -> UUID {
            queue.enqueue(direction: direction, source: "source", destination: path, totalBytes: 1,
                          connectionGeneration: generation, progressSize: { 0 }) { _ in
                XCTFail("A job cancelled before dispatch must never start")
            }
        }
        let upload = enqueue(.upload, serverA, "/file")
        let sameUpload = enqueue(.upload, serverA, "/file")
        let download = enqueue(.download, serverA, "/file")
        let otherDownload = enqueue(.download, serverB, "/file")
        let otherUpload = enqueue(.upload, serverB, "/file")
        let oldest = enqueue(.download, serverA, "/a")
        let newest = enqueue(.download, serverA, "/b")
        XCTAssertEqual(queue.transfers.filter { $0.state == .transferring }.map(\.id), [otherUpload, download, upload])
        queue.cancel(otherUpload)
        XCTAssertEqual(row(oldest)?.state, .transferring)
        XCTAssertEqual(row(newest)?.state, .waiting)
        queue.cancel(upload)
        XCTAssertEqual(row(sameUpload)?.state, .transferring)
        XCTAssertEqual(row(otherDownload)?.state, .waiting)
        queue.cancel(download)
        XCTAssertEqual(row(otherDownload)?.state, .transferring)
    }

    func testCancelThenRetryWaitsForCleanupAndUsesFreshToken() async throws {
        let cleanup = TransferGate(), finish = TransferGate()
        defer { cleanup.open(); finish.open() }
        var tokens: [CancellableProcess] = []
        var notifications: [FileTransfer] = []
        queue.onTransferEnded = { notifications.append($0) }
        let id = queue.enqueue(direction: .upload, source: "a", destination: "b", totalBytes: 100,
                               connectionGeneration: UUID(), progressSize: { 42 }) { token in
            tokens.append(token)
            if tokens.count == 1 {
                await cleanup.wait()
                throw RemoteFileError.processFailed("late failure")
            }
            await finish.wait()
        }
        try await wait { self.row(id)?.transferredBytes == 42 && tokens.count == 1 }
        let original = try XCTUnwrap(row(id)?.attemptID)
        queue.retry(id)
        XCTAssertEqual(row(id)?.attemptID, original)
        queue.cancel(id)
        XCTAssertThrowsError(try tokens[0].checkCancellation()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try tokens[0].beginPublishing()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(queue.canRetry(id))
        queue.retry(id)
        let retry = try XCTUnwrap(row(id)?.attemptID)
        XCTAssertNotEqual(retry, original)
        XCTAssertEqual(row(id)?.state, .waiting)
        XCTAssertEqual(row(id)?.transferredBytes, 0)
        cleanup.open()
        try await wait { tokens.count == 2 }
        XCTAssertFalse(tokens[0] === tokens[1])
        XCTAssertNoThrow(try tokens[1].checkCancellation())
        XCTAssertEqual(row(id)?.state, .transferring)
        XCTAssertNil(row(id)?.error)
        finish.open()
        try await wait { self.row(id)?.state == .completed }
        queue.cancel(id)
        queue.retry(id)
        XCTAssertEqual(row(id)?.state, .completed)
        XCTAssertEqual(row(id)?.transferredBytes, 100)
        XCTAssertEqual(notifications.map(\.attemptID), [retry])
    }

    func testPublishingSurvivesCancelAndDisconnectUntilTheActualResultIsAvailable() async throws {
        let generation = UUID(), finishRename = TransferGate()
        defer { finishRename.open() }
        var notifications: [FileTransfer] = []
        queue.onTransferEnded = { notifications.append($0) }
        let id = queue.enqueue(direction: .upload, source: "a", destination: "b", totalBytes: 100,
                               connectionGeneration: generation, progressSize: { 42 }) { token in
            try token.beginPublishing()
            await finishRename.wait()
            try token.checkCancellation()
        }
        try await wait { self.row(id)?.isPublishing == true }
        XCTAssertEqual(row(id)?.canCancel, false)
        queue.cancel(id)
        XCTAssertEqual(row(id)?.state, .transferring)
        let remaining = queue.invalidate(connectionGeneration: generation)
        XCTAssertEqual(remaining.count, 1)
        let publishing = try XCTUnwrap(remaining.first)
        XCTAssertFalse(publishing.isCancelled)

        // The old service must remain connected until the rename has finished and the row is final.
        var waitingForRename = false
        let drain = Task { @MainActor in
            waitingForRename = true
            await publishing.value
            return self.row(id)?.state
        }
        try await wait { waitingForRename }
        XCTAssertTrue(notifications.isEmpty)
        XCTAssertEqual(row(id)?.isPublishing, true)
        finishRename.open()
        let stateAtDisconnect = await drain.value
        XCTAssertEqual(stateAtDisconnect, .completed)
        XCTAssertEqual(row(id)?.isPublishing, false)
        XCTAssertEqual(row(id)?.transferredBytes, 100)
        XCTAssertEqual(notifications.map(\.state), [.completed])
        XCTAssertTrue(queue.invalidate(connectionGeneration: generation).isEmpty)
    }

    func testDirectoryUploadEstimatesOnceWithoutPollingTheRemoteTree() async throws {
        let finish = TransferGate(), generation = UUID()
        defer { finish.open() }
        let size: Int64 = 8 * 1024 * 1024 * 1024
        var estimates = 0, remoteSamples = 0, localSamples = 0
        let upload = queue.enqueue(direction: .upload, source: "local", destination: "remote", totalBytes: 0,
                                   connectionGeneration: generation, isDirectory: true,
                                   estimateTotalBytes: { estimates += 1; return size },
                                   progressSize: { remoteSamples += 1; return 1 }) { _ in await finish.wait() }
        let download = queue.enqueue(direction: .download, source: "other", destination: "copy", totalBytes: size,
                                     connectionGeneration: generation, isDirectory: true,
                                     progressSize: { localSamples += 1; return Int64(localSamples) }) { _ in await finish.wait() }
        // The parallel download provides a real polling cycle without a fixed sleep in the test.
        try await wait { localSamples >= 2 && self.row(upload)?.totalBytes == size }
        XCTAssertEqual(estimates, 1)
        XCTAssertEqual(remoteSamples, 0)
        XCTAssertEqual(row(upload)?.hasByteProgress, false)
        XCTAssertEqual(row(download)?.hasByteProgress, true)
        finish.open()
        try await wait { self.row(upload)?.state == .completed && self.row(download)?.state == .completed }
        XCTAssertEqual(row(upload)?.transferredBytes, size)
        XCTAssertEqual(row(upload)?.progress, 1)
    }

    func testChangedDestinationRequiresANewSelectionInsteadOfReplayingApproval() async throws {
        let id = queue.enqueue(direction: .upload, source: "file", destination: "copy", totalBytes: 16,
                               connectionGeneration: UUID(), progressSize: { 0 }) { _ in
            throw RemoteFileError.destinationChanged
        }
        try await wait { self.row(id)?.state == .failed }
        XCTAssertEqual(row(id)?.error, RemoteFileError.destinationChanged.localizedDescription)
        XCTAssertFalse(queue.canRetry(id))
        queue.retry(id)
        XCTAssertEqual(row(id)?.state, .failed)
        queue.clearCompleted()
        XCTAssertTrue(queue.transfers.isEmpty)
    }

    func testLateSizeAndProgressCannotOverwriteRetry() async throws {
        let fail = TransferGate(), stale = TransferGate(), finish = TransferGate()
        defer { fail.open(); stale.open(); finish.open() }
        var samples = 0, estimates = 0, attempts = 0, returned = 0
        let id = queue.enqueue(direction: .download, source: "a", destination: "b", totalBytes: 0,
                               connectionGeneration: UUID(), estimateTotalBytes: {
            estimates += 1
            if estimates > 1 { return 120 }
            await stale.wait()
            returned += 1
            return 5
        }, progressSize: {
            samples += 1
            if samples > 1 { return 35 }
            await stale.wait()
            returned += 1
            return 119
        }) { _ in
            attempts += 1
            if attempts == 1 { await fail.wait(); throw RemoteFileError.timeout }
            await finish.wait()
        }
        try await wait { estimates == 1 && samples == 1 }
        fail.open()
        try await wait { self.row(id)?.state == .failed }
        XCTAssertFalse(queue.hasClearableTransfers)
        queue.retry(id)
        try await wait { self.row(id)?.totalBytes == 120 && self.row(id)?.transferredBytes == 35 }
        stale.open()
        try await wait { returned == 2 }
        XCTAssertEqual(row(id)?.totalBytes, 120)
        XCTAssertEqual(row(id)?.transferredBytes, 35)
        XCTAssertNil(row(id)?.error)
        finish.open()
        try await wait { self.row(id)?.state == .completed }
    }

    func testInvalidatingAConnectionReleasesRetriesAndKeepsActiveDestinationReserved() async throws {
        let generation = UUID(), cleanup = TransferGate()
        defer { cleanup.open() }
        var started = false, cleanedUp = false
        let failed = queue.enqueue(direction: .upload, source: "a", destination: "b", totalBytes: 10,
                                   connectionGeneration: generation, progressSize: { 0 }) { _ in throw RemoteFileError.timeout }
        let running = queue.enqueue(direction: .download, source: "b", destination: "a", totalBytes: 10,
                                    connectionGeneration: generation, progressSize: { 0 }) { _ in
            started = true
            await cleanup.wait()
            cleanedUp = true
        }
        let waiting = queue.enqueue(direction: .download, source: "c", destination: "a", totalBytes: 10,
                                    connectionGeneration: generation, progressSize: { 0 }) { _ in XCTFail("Expired job ran") }
        try await wait { self.row(failed)?.state == .failed && started }
        XCTAssertTrue(queue.canRetry(failed))
        let pending = queue.invalidate(connectionGeneration: generation)
        XCTAssertEqual(pending.count, 1)
        let cancelled = try XCTUnwrap(pending.first)
        XCTAssertTrue(cancelled.isCancelled)
        XCTAssertEqual(row(running)?.state, .cancelled)
        XCTAssertEqual(row(waiting)?.state, .cancelled)
        for id in [failed, running, waiting] { XCTAssertFalse(queue.canRetry(id)) }
        XCTAssertTrue(queue.hasClearableTransfers)
        queue.clearCompleted()
        XCTAssertTrue(queue.transfers.isEmpty)
        let fresh = queue.enqueue(direction: .download, source: "d", destination: "a", totalBytes: 10,
                                  connectionGeneration: UUID(), progressSize: { 0 }) { _ in }
        XCTAssertEqual(row(fresh)?.state, .waiting)
        XCTAssertFalse(cleanedUp)
        cleanup.open()
        await cancelled.value
        XCTAssertTrue(cleanedUp)
        try await wait { self.row(fresh)?.state == .completed }
        XCTAssertEqual(queue.transfers.map(\.id), [fresh])
    }

    func testLateEstimateClampsAlreadySampledBytes() async throws {
        let estimate = TransferGate(), finish = TransferGate()
        defer { estimate.open(); finish.open() }
        let id = queue.enqueue(direction: .download, source: "a", destination: "b", totalBytes: 0,
                               estimateTotalBytes: { await estimate.wait(); return 100 },
                               progressSize: { 150 }) { _ in await finish.wait() }
        try await wait { self.row(id)?.transferredBytes == 150 }
        estimate.open()
        try await wait { self.row(id)?.totalBytes == 100 }
        XCTAssertEqual(row(id)?.transferredBytes, 100)
        XCTAssertEqual(row(id)?.progress, 1)
        queue.cancel(id)
        queue.retry(id)
        XCTAssertEqual(row(id)?.totalBytes, 0)
        XCTAssertEqual(row(id)?.transferredBytes, 0)
        finish.open()
        try await wait { self.row(id)?.state == .completed }
    }
}

// A subprocess can finish asynchronously even after receiving cancellation.
@MainActor
private final class TransferGate {
    private var opened = false
    private var pending: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { pending.append($0) }
    }

    func open() {
        opened = true
        for continuation in pending { continuation.resume() }
        pending.removeAll()
    }
}
