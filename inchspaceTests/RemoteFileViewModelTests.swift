import Combine
import XCTest
@testable import inchspace

@MainActor
final class RemoteFileViewModelTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var remote: URL { root.appending(path: "remote") }

    private func makeModel(runner: @escaping RemoteFileService.BatchRunner = { _, _ in
        XCTFail("A transfer cancelled before dispatch should not reach SFTP")
        throw RemoteFileError.noServer
    }) throws -> RemoteFileViewModel {
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        addTeardownBlock { [root] in
            UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
            try FileManager.default.removeItem(at: root)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defaults.set(root.path, forKey: "remoteFiles.lastLocalPath")
        let model = RemoteFileViewModel(defaults: defaults, remoteService: RemoteFileService(batchRunner: runner))
        model.remotePath = remote.path
        model.connectionState = .connected
        model.transfers.onTransferEnded = nil
        return model
    }

    private func item(_ name: String, kind: FileItemKind = .file) -> FileItem {
        FileItem(name: name, path: remote.appending(path: name).path, kind: kind)
    }

    func testDragIncludesWholeSelectionOnlyWhenDraggingASelectedRowOnSameConnection() throws {
        let generation = UUID()
        let first = item("中文 文件")
        let selection: Set<String> = [first.id, item("b").id]
        let drag = FilePaneDrag(item: first, selection: selection, generation: generation)
        let received = try JSONDecoder().decode(FilePaneDrag.self, from: JSONEncoder().encode(drag))
        XCTAssertEqual(received.selectedPaths(for: generation), selection)
        XCTAssertTrue(received.selectedPaths(for: UUID()).isEmpty)
        let other = item("c")
        let single = FilePaneDrag(item: other, selection: selection, generation: generation)
        XCTAssertEqual(single.selectedPaths(for: generation), [other.id])
    }

    func testBatchUploadListsOnceAndQueuesAllConflictsIncludingHiddenFiles() async throws {
        let names = ["a.txt", "b c.txt", ".hidden"]
        let listed = expectation(description: "One directory listing for the entire batch")
        listed.assertForOverFulfill = true
        let model = try makeModel { commands, _ in
            XCTAssertTrue(commands.contains("ls -la"))
            listed.fulfill()
            let lines = names.map { "-rw-r--r-- 1 owner staff 8 Apr 22 2024 ./\($0)" }
            return ProcessResult(status: 0, output: lines.joined(separator: "\n"))
        }
        defer { model.disconnect() }
        let firstConflict = expectation(description: "All items have been checked against the batch listing")
        let observer = model.$pendingConflict.compactMap { $0 }.first().sink { _ in firstConflict.fulfill() }
        defer { observer.cancel() }
        let urls = names.map { root.appending(path: $0) }
        for url in urls { try Data().write(to: url) }
        model.uploadURLs(urls, to: remote.path, generation: model.connectionGeneration)
        await fulfillment(of: [listed, firstConflict], timeout: 2)
        for name in names {
            XCTAssertEqual(model.pendingConflict?.existing?.path, remote.appending(path: name).path)
            model.resolveConflict(.cancel)
            model.conflictSheetDismissed()
        }
        XCTAssertNil(model.pendingConflict)
        XCTAssertTrue(model.transfers.transfers.isEmpty)
        XCTAssertEqual(model.checkingUploads, 0)
    }

    func testSwitchingDuringUploadCheckRequiresConfirmationAndDiscardsTheOldResult() async throws {
        let started = expectation(description: "Batch check started")
        var finish: CheckedContinuation<ProcessResult, Never>?
        let model = try makeModel { _, _ in
            await withCheckedContinuation { continuation in
                finish = continuation
                started.fulfill()
            }
        }
        defer { finish?.resume(returning: ProcessResult(status: 0, output: "")) }
        model.upload([item("a"), item("b")])
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(model.checkingUploads, 2)
        model.requestConnection(to: nil, credential: nil)
        let request = try XCTUnwrap(model.pendingConnectionChange)
        model.confirmConnectionChange(request)
        XCTAssertEqual(model.checkingUploads, 0)
        finish?.resume(returning: ProcessResult(status: 1, output: "Permission denied"))
        finish = nil
        await Task.yield()
        XCTAssertNil(model.presentedError)
        XCTAssertEqual(model.checkingUploads, 0)
        XCTAssertTrue(model.transfers.transfers.isEmpty)
    }

    func testCancellingQueuedReplacementLeavesOriginalIntact() throws {
        let model = try makeModel()
        defer { model.disconnect() }
        let original = root.appending(path: "report.txt")
        try Data("original".utf8).write(to: original)
        model.download([item("a"), item("b"), item("c"), item("report.txt")])
        model.resolveConflict(.replace)
        let queued = try XCTUnwrap(model.transfers.transfers.first { $0.destination == original.path })
        XCTAssertEqual(queued.state, .waiting)
        model.transfers.cancel(queued.id)
        XCTAssertEqual(model.transfers.transfers.first { $0.id == queued.id }?.state, .cancelled)
        XCTAssertEqual(try Data(contentsOf: original), Data("original".utf8))
    }

    func testKeepBothSkipsExistingAndAlreadyReservedNames() throws {
        let model = try makeModel()
        defer { model.disconnect() }
        for name in ["report.txt", "report 2.txt"] { try Data().write(to: root.appending(path: name)) }
        for _ in 0..<2 {
            model.download([item("report.txt")])
            model.resolveConflict(.keepBoth)
            model.conflictSheetDismissed()
        }
        let destinations = model.transfers.transfers.map(\.destination).sorted()
        XCTAssertEqual(destinations, ["report 3.txt", "report 4.txt"].map { root.appending(path: $0).path })
    }

    func testDownloadBatchSkipAndReplaceStayWithinTheSelectedRequest() throws {
        let model = try makeModel()
        defer { model.disconnect() }
        for name in ["a", "b", "c"] { try Data(name.utf8).write(to: root.appending(path: name)) }
        model.download([item("a"), item("b")])
        model.download([item("b"), item("c")])
        model.download([item("a")])
        let first = try XCTUnwrap(model.pendingConflict)
        XCTAssertEqual(model.conflicts(inBatchOf: first).map(\.item.name), ["a", "b"])
        model.resolveConflict(.cancel, applyToBatch: true, id: first.id)
        XCTAssertTrue(model.transfers.transfers.isEmpty)
        model.conflictSheetDismissed()

        let second = try XCTUnwrap(model.pendingConflict)
        XCTAssertNotEqual(first.batchID, second.batchID)
        XCTAssertEqual(model.conflicts(inBatchOf: second).map(\.item.name), ["b", "c"])
        model.resolveConflict(.replace, applyToBatch: true, id: first.id)
        XCTAssertEqual(model.pendingConflict?.id, second.id)
        XCTAssertTrue(model.transfers.transfers.isEmpty)
        model.resolveConflict(.replace, applyToBatch: true, id: second.id)
        XCTAssertEqual(model.transfers.transfers.map(\.destination).sorted(), ["b", "c"].map { root.appending(path: $0).path })
        for name in ["a", "b", "c"] {
            XCTAssertEqual(try Data(contentsOf: root.appending(path: name)), Data(name.utf8))
        }
        model.conflictSheetDismissed()
        let third = try XCTUnwrap(model.pendingConflict)
        XCTAssertNotEqual(third.batchID, second.batchID)
        XCTAssertEqual(model.conflicts(inBatchOf: third).map(\.item.name), ["a"])
    }

    func testDownloadBatchKeepBothReservesNewNamesAsEachItemIsQueued() throws {
        let model = try makeModel()
        defer { model.disconnect() }
        for name in ["report.txt", "report 2.txt"] { try Data().write(to: root.appending(path: name)) }
        let sources = (1...3).map { FileItem(name: "report.txt", path: "/folder\($0)/report.txt", kind: .file) }
        model.download(sources)
        model.download([item("report.txt")])
        let first = try XCTUnwrap(model.pendingConflict)
        model.resolveConflict(.keepBoth, applyToBatch: true, id: first.id)
        XCTAssertEqual(model.transfers.transfers.reversed().map(\.source), sources.map(\.path))
        XCTAssertEqual(model.transfers.transfers.map(\.destination).sorted(),
                       (3...5).map { root.appending(path: "report \($0).txt").path })
        model.conflictSheetDismissed()
        let next = try XCTUnwrap(model.pendingConflict)
        XCTAssertNotEqual(first.batchID, next.batchID)
        XCTAssertEqual(model.conflicts(inBatchOf: next).count, 1)
    }

    func testUploadBatchKeepBothUsesOneFreshListingAndReservesEachDestination() async throws {
        var listings = 0
        let model = try makeModel { commands, _ in
            XCTAssertTrue(commands.contains("ls -la"))
            listings += 1
            // Someone created a sibling while the conflict sheet was open.
            let names = listings == 1 ? ["report.txt"] : ["report.txt", "report 2.txt"]
            return ProcessResult(status: 0, output: names.map { "-rw-r--r-- 1 owner staff 8 Apr 22 2024 ./\($0)" }.joined(separator: "\n"))
        }
        defer { model.disconnect() }
        // Hold the worker slots so the only SFTP calls are conflict checks, never the uploads themselves.
        for index in 1...3 {
            model.transfers.enqueue(direction: .download, source: "held", destination: "slot-\(index)", totalBytes: 1,
                                    connectionGeneration: model.connectionGeneration, progressSize: { 0 }) { _ in
                try await Task.sleep(for: .seconds(30))
            }
        }
        let urls = try (1...3).map { index in
            let folder = root.appending(path: "folder \(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let url = folder.appending(path: "report.txt")
            try Data("file \(index)".utf8).write(to: url)
            return url
        }
        let ready = expectation(description: "The first batch conflict is visible")
        let observer = model.$pendingConflict.compactMap { $0 }.first().sink { _ in ready.fulfill() }
        defer { observer.cancel() }
        model.uploadURLs(urls, to: remote.path, generation: model.connectionGeneration)
        await fulfillment(of: [ready], timeout: 2)
        let first = try XCTUnwrap(model.pendingConflict)
        XCTAssertEqual(model.conflicts(inBatchOf: first).count, urls.count)
        XCTAssertEqual(listings, 1)

        let queued = expectation(description: "All keep-both names have been chosen")
        let check = model.$checkingUploads.dropFirst().first(where: { $0 == 0 }).sink { _ in queued.fulfill() }
        defer { check.cancel() }
        model.resolveConflict(.keepBoth, applyToBatch: true, id: first.id)
        model.conflictSheetDismissed()
        await fulfillment(of: [queued], timeout: 2)
        XCTAssertNil(model.pendingConflict)
        XCTAssertEqual(listings, 2)
        let uploads = model.transfers.transfers.filter { $0.direction == .upload }
        XCTAssertEqual(uploads.reversed().map(\.source), urls.map(\.path))
        XCTAssertEqual(uploads.map(\.destination).sorted(), (3...5).map { remote.appending(path: "report \($0).txt").path })
        XCTAssertTrue(uploads.allSatisfy { $0.state == .waiting })
    }

    func testFolderDownloadRequiresConfirmationToDisconnectAndCannotRetryAfterwards() throws {
        let model = try makeModel()
        defer { model.disconnect() }
        let generation = model.connectionGeneration
        model.download([item("Documents", kind: .directory)])
        let row = try XCTUnwrap(model.transfers.transfers.first)
        XCTAssertEqual(row.connectionGeneration, generation)
        XCTAssertEqual(row.state, .transferring)
        model.requestConnection(to: nil, credential: nil)
        let request = try XCTUnwrap(model.pendingConnectionChange)
        XCTAssertEqual(model.connectionState, .connected)
        XCTAssertEqual(model.connectionGeneration, generation)
        model.confirmConnectionChange(request)
        XCTAssertNil(model.pendingConnectionChange)
        XCTAssertEqual(model.connectionState, .disconnected)
        XCTAssertNotEqual(model.connectionGeneration, generation)
        XCTAssertFalse(model.transfers.canRetry(row.id))
        model.transfers.retry(row.id)
        XCTAssertEqual(model.transfers.transfers.first?.state, .cancelled)
    }

    func testInvalidNameKeepsPromptOpenAndDoesNotSilentlyTrimOrCreate() throws {
        let model = try makeModel()
        model.promptForNewDirectory(isLocal: true)
        var prompt = try XCTUnwrap(model.fileNamePrompt)
        for name in ["", " ", ".", "..", " padded", "padded ", "a/b", "a\nb", "a\0b", "a\tb", String(repeating: "a", count: 256)] {
            prompt.name = name
            XCTAssertNotNil(prompt.validationError, name)
            model.applyFileNamePrompt(prompt)
            XCTAssertEqual(model.fileNamePrompt?.id, prompt.id)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["remote"])
        prompt.name = ".中文 目录"
        XCTAssertNil(prompt.validationError)
        XCTAssertNotNil(prompt.notice)
        model.applyFileNamePrompt(prompt)
        XCTAssertNil(model.fileNamePrompt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: prompt.name).path))
    }

    func testRemoteNameLimitsUseUTF8AndAllowUnixNames() {
        var prompt = FileNamePrompt(kind: .createDirectory, isLocal: false, item: nil, name: String(repeating: "名", count: 85))
        XCTAssertNil(prompt.validationError)
        prompt.name += "a"
        XCTAssertNotNil(prompt.validationError)
        prompt.name = "12:30"
        XCTAssertNil(prompt.validationError)
        prompt.name = ".env"
        XCTAssertNil(prompt.validationError)
        XCTAssertNotNil(prompt.notice)
    }

    func testDisconnectClearsRemotePromptsAndIgnoresLateRename() throws {
        let model = try makeModel()
        let file = item("before.txt")
        model.pendingRemoteDeletion = [file]
        model.promptForRename(file, isLocal: false)
        let stale = try XCTUnwrap(model.fileNamePrompt)
        model.requestConnection(to: nil, credential: nil)
        XCTAssertTrue(model.pendingRemoteDeletion.isEmpty)
        XCTAssertNil(model.fileNamePrompt)
        model.promptForNewDirectory(isLocal: true)
        let current = try XCTUnwrap(model.fileNamePrompt)
        model.applyFileNamePrompt(stale)
        XCTAssertEqual(model.fileNamePrompt?.id, current.id)
    }

    func testLateDismissalDoesNotHideTheNewConnectionsConflict() throws {
        let model = try makeModel()
        let previous = PendingTransferConflict(direction: .upload, item: item("previous"), destination: "/previous", existingSize: 0)
        model.queueConflict(previous)
        model.disconnect()
        let current = PendingTransferConflict(direction: .upload, item: item("current"), destination: "/current", existingSize: 0)
        model.queueConflict(current)
        XCTAssertEqual(model.pendingConflict?.id, current.id)
        model.conflictSheetDismissed()
        XCTAssertEqual(model.pendingConflict?.id, current.id)
    }
}
