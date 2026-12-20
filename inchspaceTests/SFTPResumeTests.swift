import XCTest
@testable import inchspace

/// Exercise OpenSSH's actual get/put/reget/reput commands over local pipes, without a network or credentials.
@MainActor
final class SFTPResumeTests: XCTestCase {
    private let queue = TransferManager()
    private let bytes = Data(repeating: 0x2a, count: 256 * 1024) + Data(repeating: 0xcc, count: 1024 * 1024)

    private func wait(until ready: () async throws -> Bool) async throws {
        for _ in 0..<400 {
            if try await ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw RemoteFileError.timeout
    }

    private func row(_ id: UUID) -> FileTransfer? { queue.transfers.first { $0.id == id } }

    private func prepare(_ direction: TransferDirection, limitSpeed: Bool = false, separateLocalVolume: Bool = false) async throws -> ResumeFixture {
        let fixture = try ResumeFixture(bytes: bytes, limitSpeed: limitSpeed, separateLocal: separateLocalVolume ? direction : nil)
        addTeardownBlock { [root = fixture.root] in try FileManager.default.removeItem(at: root) }
        let service = RemoteFileService { [weak fixture] batch, token in
            try Task.checkCancellation()
            return try await XCTUnwrap(fixture).run(batch, token)
        }
        let remote = direction == .upload ? fixture.destination : fixture.source
        let listed = try await service.existingItem(at: remote.path)
        let local = direction == .upload ? fixture.source : fixture.destination
        let file = try LocalFileService().item(at: local)
        let item = try XCTUnwrap(direction == .upload ? file : listed)
        let existing = try XCTUnwrap(direction == .download ? file : listed)
        let plan = try XCTUnwrap(service.resumePlan(for: item, direction: direction, destination: fixture.destination.path, replacing: existing))
        fixture.plan = plan
        return fixture
    }

    private func enqueue(_ direction: TransferDirection, limitSpeed: Bool = false) async throws -> ResumeFixture {
        let fixture = try await prepare(direction, limitSpeed: limitSpeed)
        let plan = try XCTUnwrap(fixture.plan)
        let item = plan.snapshot.source
        fixture.id = queue.enqueue(direction: direction, source: item.path, destination: fixture.destination.path,
                                   totalBytes: item.size, connectionGeneration: fixture.generation, serverName: "Test", resumePlan: plan,
                                   progressSize: { await plan.progressSize() }) { token in
            token.publishWarning = try await plan.transfer(cancellation: token)
        }
        return fixture
    }

    private func persisted(_ snapshot: SFTPResumePlan.Snapshot) throws -> SFTPResumePlan.Snapshot {
        let decoded = try PropertyListDecoder().decode(SFTPResumePlan.Snapshot.self, from: PropertyListEncoder().encode(snapshot))
        XCTAssertEqual(decoded, snapshot)
        try decoded.validate()
        return decoded
    }

    // Capture only what was durable when get/put started. The live process will handle the error,
    // but recovery after a crash cannot rely on any checkpoint written by that handler.
    private func interrupt(_ fixture: ResumeFixture) async throws -> SFTPResumePlan.Snapshot {
        let plan = try XCTUnwrap(fixture.plan)
        var beforeCopy: [SFTPResumePlan.Snapshot] = []
        var afterCopy: SFTPResumePlan.Snapshot?
        plan.onCheckpoint = { _ in
            if fixture.interruptFirstCopy { beforeCopy.append(plan.snapshot) }
            else { afterCopy = plan.snapshot }
        }
        defer { plan.onCheckpoint = nil }
        do {
            try await plan.transfer(cancellation: CancellableProcess())
            XCTFail("The first batch must fail after transferring a real prefix")
        } catch RemoteFileError.processFailed {}
        XCTAssertGreaterThanOrEqual(beforeCopy.count, 2)
        XCTAssertNotNil(beforeCopy.first?.stagingPath)
        XCTAssertNotEqual(beforeCopy.first, beforeCopy.last)
        XCTAssertEqual(afterCopy, plan.snapshot)
        return try persisted(XCTUnwrap(beforeCopy.last))
    }

    func testRestartDuringCopyResumesFromTheActualPrefixWithANewService() async throws {
        for direction in [TransferDirection.upload, .download] {
            let fixture = try await prepare(direction)
            let interrupted = try await interrupt(fixture)
            XCTAssertEqual(interrupted.partialBytes, 0)
            XCTAssertEqual(fixture.plan.partialBytes, Int64(fixture.prefix.count))
            XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)

            let recovered = try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: interrupted)
            let actualSize = await recovered.progressSize()
            XCTAssertEqual(actualSize, Int64(fixture.prefix.count))
            XCTAssertTrue(recovered.hasCheckpoint)
            let warning = try await recovered.transfer(cancellation: CancellableProcess())
            XCTAssertNil(warning)
            XCTAssertTrue(fixture.commands.contains { $0.hasPrefix(direction == .upload ? "reput " : "reget ") })
            XCTAssertEqual(try Data(contentsOf: fixture.destination), bytes)
            XCTAssertFalse(recovered.hasCheckpoint)
            XCTAssertNil(recovered.snapshot.stagingPath)
            XCTAssertTrue(try fixture.stagingFiles().isEmpty)
        }
    }

    func testDisconnectDuringUploadDoesNotWaitForAnAdditionalRemoteListing() async throws {
        let fixture = try await prepare(.upload)
        fixture.plan.isDisconnecting = true
        _ = try await interrupt(fixture)
        XCTAssertTrue(try XCTUnwrap(fixture.commands.last).hasPrefix("put "))
        XCTAssertEqual(fixture.plan.partialBytes, 0)
        let saved = try persisted(fixture.plan.snapshot)
        let recovered = try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: saved)
        try await recovered.transfer(cancellation: CancellableProcess())
        XCTAssertTrue(fixture.commands.contains { $0.hasPrefix("reput ") })
        XCTAssertEqual(try Data(contentsOf: fixture.destination), bytes)
    }

    func testRestartAfterTruncatingOverlapUsesShorterActualDownloadLength() async throws {
        let fixture = try await prepare(.download)
        _ = try await interrupt(fixture)
        let plan = try XCTUnwrap(fixture.plan)
        var resuming: SFTPResumePlan.Snapshot?
        fixture.interruptResume = true
        plan.onCheckpoint = { _ in if fixture.interruptResume { resuming = plan.snapshot } }
        defer { plan.onCheckpoint = nil }
        do {
            try await plan.transfer(cancellation: CancellableProcess())
            XCTFail("The retry should be interrupted before reget supplies the overlap")
        } catch RemoteFileError.timeout {}
        let interrupted = try persisted(XCTUnwrap(resuming))
        // The catch handler restored the overlap. Recreate the shorter file a crash leaves on disk.
        let payload = URL(fileURLWithPath: try XCTUnwrap(interrupted.stagingPath)).appending(path: "payload")
        let file = try FileHandle(forWritingTo: payload)
        try file.truncate(atOffset: UInt64(fixture.prefix.count - 64 * 1024))
        try file.close()
        let recovered = try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: interrupted)
        let actualSize = await recovered.progressSize()
        XCTAssertLessThan(actualSize, interrupted.partialBytes)
        try await recovered.transfer(cancellation: CancellableProcess())
        XCTAssertEqual(try Data(contentsOf: fixture.destination), bytes)
        XCTAssertTrue(try fixture.stagingFiles().isEmpty)
    }

    func testRestartBeforeFirstPutRechecksReplacementApprovalBeforeWritingAnything() async throws {
        let fixture = try await prepare(.upload)
        let saved = try persisted(fixture.plan.snapshot)
        XCTAssertNil(saved.stagingPath)
        let changed = Data("someone else's changes".utf8)
        try changed.write(to: fixture.destination)
        let recovered = try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: saved)
        do {
            try await recovered.transfer(cancellation: CancellableProcess())
            XCTFail("A new connection must not reuse stale approval")
        } catch RemoteFileError.destinationChanged {}
        XCTAssertFalse(fixture.commands.contains { $0.hasPrefix("put ") || $0.hasPrefix("reput ") })
        XCTAssertEqual(try Data(contentsOf: fixture.destination), changed)
        XCTAssertTrue(try fixture.stagingFiles().isEmpty)
    }

    func testRestoredDownloadRejectsReplacedLocalDestinationEvenWithSameSizeAndTimestamp() async throws {
        let fixture = try await prepare(.download)
        _ = try await interrupt(fixture)
        let saved = try persisted(fixture.plan.snapshot)
        let changed = Data(repeating: 0x33, count: fixture.original.count)
        try changed.write(to: fixture.destination, options: .atomic)
        let date = try XCTUnwrap(saved.existing?.modifiedAt)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fixture.destination.path)
        let recovered = try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: saved)
        do {
            try await recovered.transfer(cancellation: CancellableProcess())
            XCTFail("File identity must be checked before overwriting the original")
        } catch RemoteFileError.destinationChanged {}
        XCTAssertFalse(fixture.commands.contains { $0.hasPrefix("reget ") })
        XCTAssertEqual(try Data(contentsOf: fixture.destination), changed)
        XCTAssertTrue(try fixture.stagingFiles().isEmpty)
    }

    func testUnavailableLocalVolumeRetainsBothCheckpointsUntilItReturns() async throws {
        for direction in [TransferDirection.upload, .download] {
            let fixture = try await prepare(direction, separateLocalVolume: true)
            _ = try await interrupt(fixture)
            let saved = try persisted(fixture.plan.snapshot)
            let recovered = try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: saved)
            let unmounted = fixture.root.appending(path: "unmounted")
            try FileManager.default.moveItem(at: fixture.localVolume, to: unmounted)
            do {
                try await recovered.transfer(cancellation: CancellableProcess())
                XCTFail("An unavailable source or destination parent must stop the attempt")
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {}
            XCTAssertEqual(recovered.snapshot, saved)
            XCTAssertFalse(fixture.commands.contains { $0.hasPrefix("rm ") })
            try FileManager.default.moveItem(at: unmounted, to: fixture.localVolume)
            try await recovered.transfer(cancellation: CancellableProcess())
            XCTAssertTrue(fixture.commands.contains { $0.hasPrefix(direction == .upload ? "reput " : "reget ") })
            XCTAssertEqual(try Data(contentsOf: fixture.destination), bytes)
            XCTAssertTrue(try fixture.stagingFiles().isEmpty)
        }
    }

    func testMissingApprovedLocalTargetDoesNotDiscardOrPublishTheDownload() async throws {
        let fixture = try await prepare(.download)
        _ = try await interrupt(fixture)
        let saved = try persisted(fixture.plan.snapshot)
        try FileManager.default.removeItem(at: fixture.destination)
        let recovered = try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: saved)
        do {
            try await recovered.transfer(cancellation: CancellableProcess())
            XCTFail("A missing original is not permission to publish")
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {}
        XCTAssertEqual(recovered.snapshot, saved)
        XCTAssertEqual(try fixture.stagingFiles().count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
    }

    func testRevokedDownloadApprovalLeavesTheOriginalUntouched() async throws {
        let fixture = try await prepare(.download)
        fixture.interruptFirstCopy = false
        let token = CancellableProcess()
        token.onPublishing = { XCTFail("Publication must not begin without approval") }
        var checked = false
        do {
            try await fixture.plan.transfer(cancellation: token) {
                checked = true
                XCTAssertTrue(fixture.commands.contains { $0.hasPrefix("get ") })
                return false
            }
            XCTFail("The approval was revoked immediately before publication")
        } catch is CancellationError {}
        XCTAssertTrue(checked)
        XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)
        XCTAssertEqual(fixture.plan.partialBytes, Int64(bytes.count))
        let warning = await fixture.plan.discard()
        XCTAssertNil(warning)
        XCTAssertTrue(try fixture.stagingFiles().isEmpty)
    }

    func testVolumeIgnoringPrivatePermissionsLeavesNoEmptyStagingDirectory() throws {
        let fixture = try ResumeFixture(bytes: bytes, limitSpeed: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let target = LocalDownload(destination: fixture.destination.path)
        try target.createStagingDirectory()
        let identity = try LocalFileIdentity(target.directory)
        // Simulate a volume that accepted mkdir but did not honor the requested private mode.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.directory.path)
        XCTAssertThrowsError(try target.createPartial(inNewDirectory: identity, permissions: "-rw-r--r--")) { error in
            guard case SFTPResumeError.privateStagingUnavailable = error else { return XCTFail(error.localizedDescription) }
        }
        XCTAssertTrue(try fixture.stagingFiles().isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)
    }

    func testEstablishedCheckpointNeverAcceptsWeakenedDirectoryPermissions() async throws {
        let fixture = try await prepare(.download)
        _ = try await interrupt(fixture)
        let saved = try persisted(fixture.plan.snapshot)
        let folder = try XCTUnwrap(saved.stagingPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        let recovered = try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: saved)
        do {
            try await recovered.transfer(cancellation: CancellableProcess())
            XCTFail("An existing checkpoint must retain its private directory")
        } catch SFTPResumeError.partialChanged {}
        XCTAssertFalse(fixture.commands.contains { $0.hasPrefix("reget ") })
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder).appending(path: "payload")), fixture.prefix)
        XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)
    }

    func testCleanCheckpointRefusesMoreBytesEvenIfTheyMatchTheSource() async throws {
        for direction in [TransferDirection.upload, .download] {
            let fixture = try await prepare(direction)
            _ = try await interrupt(fixture)
            let saved = try persisted(fixture.plan.snapshot)
            let staging = URL(fileURLWithPath: try XCTUnwrap(saved.stagingPath))
            let payload = direction == .upload ? staging : staging.appending(path: "payload")
            let changed = bytes.prefix(fixture.prefix.count + 8192)
            try changed.write(to: payload)
            let recovered = try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: saved)
            do {
                try await recovered.transfer(cancellation: CancellableProcess())
                XCTFail("A clean checkpoint must not adopt a modified file")
            } catch SFTPResumeError.partialChanged {}
            XCTAssertEqual(try Data(contentsOf: payload), changed)
            XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)
        }
    }

    func testOfflineDiscardOnlyRemovesIdentifiedDownloadPayloads() async throws {
        let fixture = try await prepare(.download)
        let interrupted = try await interrupt(fixture)
        let staging = URL(fileURLWithPath: try XCTUnwrap(interrupted.stagingPath))
        let unrelated = staging.appending(path: "notes.txt")
        try fixture.original.write(to: unrelated)
        let warning = await interrupted.discardLocal()
        XCTAssertNotNil(warning)
        XCTAssertEqual(try Data(contentsOf: unrelated), fixture.original)
        try FileManager.default.removeItem(at: unrelated)
        let cleaned = await interrupted.discardLocal()
        XCTAssertNil(cleaned)
        XCTAssertTrue(try fixture.stagingFiles().isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)

        // A local -D SFTP server gives the remote path a real local counterpart. Never touch it.
        let upload = try await prepare(.upload)
        let remote = try await interrupt(upload)
        _ = await remote.discardLocal()
        XCTAssertEqual(try upload.stagingFiles().count, 1)
    }

    func testReplacedPayloadCannotBeResumedOrRemovedUsingACrashSnapshot() async throws {
        let fixture = try await prepare(.download)
        let interrupted = try await interrupt(fixture)
        let staging = URL(fileURLWithPath: try XCTUnwrap(interrupted.stagingPath))
        let payload = staging.appending(path: "payload")
        try fixture.prefix.write(to: payload, options: .atomic)
        let warning = await interrupted.discardLocal()
        XCTAssertNotNil(warning)
        let recovered = try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: interrupted)
        do {
            try await recovered.transfer(cancellation: CancellableProcess())
            XCTFail("A matching prefix with a different identity must be left untouched")
        } catch SFTPResumeError.partialChanged {}
        XCTAssertEqual(try Data(contentsOf: payload), fixture.prefix)
        XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)
    }

    func testOfflineCleanupRejectsHardLinksAndRedirectedStagingDirectories() async throws {
        let fixture = try await prepare(.download)
        let interrupted = try await interrupt(fixture)
        let staging = URL(fileURLWithPath: try XCTUnwrap(interrupted.stagingPath))
        let payload = staging.appending(path: "payload")
        let alias = fixture.root.appending(path: "alias")
        let manager = FileManager.default
        try manager.linkItem(at: payload, to: alias)
        let linked = await interrupted.discardLocal()
        XCTAssertNotNil(linked)
        XCTAssertEqual(try Data(contentsOf: payload), fixture.prefix)
        try manager.removeItem(at: alias)
        try manager.moveItem(at: staging, to: alias)
        try manager.createSymbolicLink(at: staging, withDestinationURL: alias)
        let redirected = await interrupted.discardLocal()
        XCTAssertNotNil(redirected)
        XCTAssertEqual(try Data(contentsOf: alias.appending(path: "payload")), fixture.prefix)
    }

    func testMalformedSnapshotCannotRedirectOfflineCleanup() async throws {
        let fixture = try await prepare(.download)
        let interrupted = try await interrupt(fixture)
        let data = try JSONEncoder().encode(interrupted)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["destination"] = fixture.root.path + "/../" + fixture.root.lastPathComponent + "/target"
        object["existing"] = nil
        object["localVersion"] = nil
        let forged = try JSONDecoder().decode(SFTPResumePlan.Snapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try forged.validate())
        XCTAssertThrowsError(try SFTPResumePlan(service: RemoteFileService(batchRunner: fixture.run), snapshot: forged))
        let warning = await forged.discardLocal()
        XCTAssertNotNil(warning)
        XCTAssertEqual(try fixture.stagingFiles().count, 1)
    }

    func testPauseRunningOpenSSHProcessAndResumeBothDirections() async throws {
        for direction in [TransferDirection.upload, .download] {
            let fixture = try await enqueue(direction, limitSpeed: true)
            let id = fixture.id
            let attempt = try XCTUnwrap(row(id)?.attemptID)
            try await wait { await fixture.plan.progressSize() > 96 * 1024 }
            XCTAssertEqual(row(id)?.canPause, true)
            queue.pause(id)
            try await wait { self.row(id)?.hasPartialData == true }
            let paused = try XCTUnwrap(row(id))
            XCTAssertTrue(paused.canResume)
            XCTAssertEqual(paused.serverName, "Test")
            XCTAssertGreaterThan(paused.transferredBytes, 0)
            XCTAssertLessThan(paused.transferredBytes, paused.totalBytes)
            XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)
            queue.resume(id)
            XCTAssertNotEqual(row(id)?.attemptID, attempt)
            try await wait { self.row(id)?.state != .transferring && self.row(id)?.state != .waiting }
            XCTAssertEqual(row(id)?.state, .completed, row(id)?.error ?? "")
            XCTAssertEqual(row(id)?.hasPartialData, false)
            XCTAssertTrue(fixture.commands.contains { $0.hasPrefix(direction == .upload ? "reput " : "reget ") })
            XCTAssertEqual(try Data(contentsOf: fixture.destination), bytes)
            XCTAssertTrue(try fixture.stagingFiles().isEmpty)
        }
    }

    func testFailureRetainsThePrefixForRetryAndNeverOverwritesAChangedDestination() async throws {
        for direction in [TransferDirection.upload, .download] {
            let fixture = try await enqueue(direction)
            try await wait { self.row(fixture.id)?.state == .failed }
            XCTAssertEqual(row(fixture.id)?.hasPartialData, true)
            XCTAssertEqual(row(fixture.id)?.transferredBytes, Int64(fixture.prefix.count))
            queue.retry(fixture.id)
            try await wait { self.row(fixture.id)?.state == .completed || self.row(fixture.id)?.state == .failed }
            XCTAssertEqual(row(fixture.id)?.state, .completed, row(fixture.id)?.error ?? "")
            XCTAssertTrue(fixture.commands.contains { $0.hasPrefix(direction == .upload ? "reput " : "reget ") })
            XCTAssertEqual(try Data(contentsOf: fixture.destination), bytes)
            XCTAssertTrue(try fixture.stagingFiles().isEmpty)

            let changed = try await enqueue(direction)
            try await wait { self.row(changed.id)?.state == .failed }
            try Data("changed since approval".utf8).write(to: changed.destination)
            queue.retry(changed.id)
            try await wait { self.row(changed.id)?.state == .failed }
            XCTAssertFalse(queue.canRetry(changed.id))
            XCTAssertEqual(try String(contentsOf: changed.destination, encoding: .utf8), "changed since approval")
            XCTAssertTrue(try changed.stagingFiles().isEmpty)
        }
    }

    func testSameSizeSourceChangeWithRestoredTimestampCannotSpliceVersions() async throws {
        for direction in [TransferDirection.upload, .download] {
            let fixture = try await enqueue(direction)
            try await wait { self.row(fixture.id)?.state == .failed }
            let date = try XCTUnwrap(try fixture.source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            try Data(repeating: 0xcd, count: bytes.count).write(to: fixture.source)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fixture.source.path)
            queue.retry(fixture.id)
            try await wait { self.row(fixture.id)?.state == .failed || self.row(fixture.id)?.state == .completed }
            XCTAssertEqual(row(fixture.id)?.error, SFTPResumeError.sourceChanged.localizedDescription)
            XCTAssertFalse(queue.canRetry(fixture.id))
            XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)
            XCTAssertTrue(try fixture.stagingFiles().isEmpty)
        }
    }

    func testInterruptedRegetKeepsTheCompleteOriginalPrefixForAnotherRetry() async throws {
        let fixture = try await enqueue(.download)
        try await wait { self.row(fixture.id)?.state == .failed }
        fixture.interruptResume = true
        queue.retry(fixture.id)
        try await wait { self.row(fixture.id)?.state == .failed }
        XCTAssertEqual(row(fixture.id)?.transferredBytes, Int64(fixture.prefix.count))
        let folder = try XCTUnwrap(try fixture.stagingFiles().first)
        XCTAssertEqual(try Data(contentsOf: fixture.root.appending(path: folder).appending(path: "payload")), fixture.prefix)
        queue.retry(fixture.id)
        try await wait { self.row(fixture.id)?.state == .completed }
        XCTAssertEqual(try Data(contentsOf: fixture.destination), bytes)
    }

    func testUploadRechecksUnknownOffsetAfterLosingConnectionDuringCheckpoint() async throws {
        let fixture = try await enqueue(.upload)
        fixture.unavailableAfterCopy = true
        try await wait { self.row(fixture.id)?.state == .failed }
        XCTAssertTrue(try XCTUnwrap(row(fixture.id)).hasPartialData)
        XCTAssertEqual(row(fixture.id)?.transferredBytes, 0)
        XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)
        fixture.unavailableAfterCopy = false
        queue.retry(fixture.id)
        try await wait { self.row(fixture.id)?.state == .completed }
        XCTAssertTrue(fixture.commands.contains { $0.hasPrefix("reput ") })
        XCTAssertEqual(try Data(contentsOf: fixture.destination), bytes)
        XCTAssertTrue(try fixture.stagingFiles().isEmpty)
    }

    func testChangedPartialRequiresAFullRetryAndCannotBePublished() async throws {
        for direction in [TransferDirection.upload, .download] {
            let fixture = try await enqueue(direction)
            try await wait { self.row(fixture.id)?.state == .failed }
            let staging = fixture.root.appending(path: try XCTUnwrap(try fixture.stagingFiles().first))
            let partial = direction == .upload ? staging : staging.appending(path: "payload")
            let date = try XCTUnwrap(try partial.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            let replacement = Data(repeating: 0x80, count: fixture.prefix.count)
            try replacement.write(to: partial)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: partial.path)
            queue.retry(fixture.id)
            try await wait { self.row(fixture.id)?.state == .failed || self.row(fixture.id)?.state == .completed }
            XCTAssertEqual(row(fixture.id)?.error, SFTPResumeError.partialChanged.localizedDescription)
            XCTAssertEqual(row(fixture.id)?.hasPartialData, false)
            XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)
            if direction == .upload {
                XCTAssertTrue(fixture.commands.contains { $0.hasPrefix("reget ") })
                XCTAssertFalse(fixture.commands.contains { $0.hasPrefix("rm ") })
                XCTAssertEqual(try Data(contentsOf: partial), replacement)
            }
            queue.retry(fixture.id)
            try await wait { self.row(fixture.id)?.state == .completed }
            XCTAssertEqual(try Data(contentsOf: fixture.destination), bytes)
        }
    }

    func testClearCancelAndDisconnectDiscardOnlyTheOwnedStagingArea() async throws {
        let upload = try await enqueue(.upload)
        let download = try await enqueue(.download)
        try await wait { self.row(upload.id)?.state == .failed && self.row(download.id)?.state == .failed }
        XCTAssertEqual(try upload.stagingFiles().count, 1)
        XCTAssertEqual(try download.stagingFiles().count, 1)
        for task in queue.invalidate(connectionGeneration: upload.generation) { await task.value }
        XCTAssertTrue(try upload.stagingFiles().isEmpty)
        XCTAssertEqual(try download.stagingFiles().count, 1)
        XCTAssertTrue(queue.canRetry(download.id))
        queue.clearCompleted()
        XCTAssertTrue(queue.transfers.isEmpty)
        for task in queue.invalidate(connectionGeneration: download.generation) { await task.value }
        XCTAssertTrue(try download.stagingFiles().isEmpty)

        let paused = try await enqueue(.upload, limitSpeed: true)
        try await wait { await paused.plan.progressSize() > 0 }
        queue.pause(paused.id)
        queue.cancel(paused.id)
        for task in queue.invalidate(connectionGeneration: paused.generation) { await task.value }
        XCTAssertEqual(row(paused.id)?.state, .cancelled)
        XCTAssertTrue(try paused.stagingFiles().isEmpty)
        XCTAssertEqual(try Data(contentsOf: paused.destination), paused.original)
    }

    func testEditorPreservesPermissionsAndChecksApprovalAfterStaging() async throws {
        let fixture = try ResumeFixture(bytes: bytes, limitSpeed: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.interruptFirstCopy = false
        let service = RemoteFileService(batchRunner: fixture.run)
        try FileManager.default.setAttributes([.posixPermissions: 0o751], ofItemAtPath: fixture.destination.path)
        let existing = try await service.existingItem(at: fixture.destination.path)
        do {
            try await service.upload(localPath: fixture.source.path, remotePath: fixture.destination.path, replacing: existing,
                                     preservePermissions: true, shouldPublish: { false }, cancellation: CancellableProcess())
            XCTFail("Approval was revoked before rename")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.original)
        XCTAssertTrue(try fixture.stagingFiles().isEmpty)
        try await service.upload(localPath: fixture.source.path, remotePath: fixture.destination.path, replacing: existing,
                                 preservePermissions: true, cancellation: CancellableProcess())
        XCTAssertEqual(try Data(contentsOf: fixture.destination), bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.destination.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o751)
    }
}

@MainActor
private final class ResumeFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let generation = UUID()
    let original = Data("approved original".utf8)
    let prefix: Data
    let limitSpeed: Bool
    let separateLocal: TransferDirection?
    var localVolume: URL { root.appending(path: "mounted") }
    var source: URL { (separateLocal == .upload ? localVolume : root).appending(path: "源 文件.bin") }
    var destination: URL { (separateLocal == .download ? localVolume : root).appending(path: "保存 文件.bin") }
    var interruptFirstCopy = true
    var interruptResume = false
    var unavailableAfterCopy = false
    var commands: [String] = []
    var plan: SFTPResumePlan!
    var id = UUID()

    init(bytes: Data, limitSpeed: Bool, separateLocal: TransferDirection? = nil) throws {
        self.limitSpeed = limitSpeed
        self.separateLocal = separateLocal
        prefix = bytes.prefix(192 * 1024)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        if separateLocal != nil { try FileManager.default.createDirectory(at: localVolume, withIntermediateDirectories: false) }
        try bytes.write(to: source)
        try original.write(to: destination)
        try prefix.write(to: root.appending(path: "prefix"))
    }

    func stagingFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".inchspace-transfer-") }
    }

    func run(_ commands: String, _ token: CancellableProcess?) async throws -> ProcessResult {
        self.commands.append(commands)
        if unavailableAfterCopy && !interruptFirstCopy { throw RemoteFileError.timeout }
        var arguments = ["-q", "-b", "-", "-D", "/usr/libexec/sftp-server"]
        var batch = commands
        if interruptResume, commands.hasPrefix("reget ") {
            interruptResume = false
            throw RemoteFileError.timeout
        }
        if interruptFirstCopy, commands.hasPrefix("put ") || commands.hasPrefix("get ") {
            interruptFirstCopy = false
            if limitSpeed {
                arguments += ["-l", "4096", "-R", "1", "-B", "8192"]
            } else {
                // Transfer a real prefix and append a command that fails so the batch exits nonzero.
                batch = commands.replacingOccurrences(of: source.path, with: root.appending(path: "prefix").path)
                batch += "cd \"\(root.appending(path: "missing").path)\"\n"
            }
        }
        return try await OpenSSHProcess.run(executable: "/usr/bin/sftp", arguments: arguments, input: Data(batch.utf8),
                                            environment: RemoteFileService.sftpEnvironment, cancellation: token)
    }
}
