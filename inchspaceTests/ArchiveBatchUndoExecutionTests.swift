import XCTest
@testable import inchspace

@MainActor
final class ArchiveBatchUndoExecutionTests: XCTestCase {
    private struct Fixture {
        let workspace: URL
        let database: URL
        let service: ArchiveService
        let model: ArchiveViewModel
        let defaults: UserDefaults
        let plan: ArchiveAIPlan

        func review() throws -> ArchiveBatchUndoRequest {
            let batch = try XCTUnwrap(model.batches.first)
            XCTAssertNil(batch.issue)
            return try XCTUnwrap(model.reviewBatch(batch))
        }
    }

    private enum Scenario { case files, removedEmptyFolder, movedFolder }

    /// Drive the real journal and workspace using a local, deterministic plan. No model provider is attached.
    private func fixture(_ scenario: Scenario = .files) async throws -> Fixture {
        let suite = "ArchiveBatchUndo.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "archive.autopilot.onboarded")
        let root = try ArchiveFileSystem.physicalFolder(FileManager.default.temporaryDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let workspace = root.appending(path: "workspace", directoryHint: .isDirectory)
        let database = root.appending(path: "database", directoryHint: .isDirectory)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let service = try ArchiveService(directory: database)
        let folder = ArchiveFolder(role: .workspace, url: workspace,
                                   bookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: workspace),
                                   directoryPermission: .init(canCreate: true, canRemoveEmpty: true))
        try await service.configure(.init(folders: [folder], stableSeconds: 0))
        let rootID = folder.id.uuidString
        var actions: [ArchiveAIDirectoryRequest] = []
        var paths: [String] = []
        if scenario == .movedFolder {
            try FileManager.default.createDirectory(at: workspace.appending(path: "Old"), withIntermediateDirectories: false)
            actions.append(.init(action: .move, rootID: rootID, relativePath: "New", reason: "归类", source: "Old"))
        } else {
            try FileManager.default.createDirectory(at: workspace.appending(path: "Empty"), withIntermediateDirectories: false)
            actions.append(.init(action: .removeEmpty, rootID: rootID, relativePath: "Empty", reason: "清理"))
        }
        if scenario == .files {
            actions.append(.init(action: .create, rootID: rootID, relativePath: "Docs", reason: "归类"))
            for name in ["one.txt", "two.txt"] {
                let file = workspace.appending(path: name)
                try Data(name.utf8).write(to: file)
                paths.append(file.path)
            }
        }
        let context = try await service.prepareContext(paths: paths)
        let requests = context.files.map {
            ArchiveAIFileRequest(fileID: $0.id, rootID: rootID, relativeDirectory: "Docs", reason: "归类",
                                 proposedName: "saved-" + $0.source.lastPathComponent)
        }
        var records: [String: ArchiveFileRecord] = [:]
        for file in context.files {
            records[file.source.path] = ArchiveFileRecord(path: file.source.path, fingerprint: file.fingerprint,
                originalName: file.source.lastPathComponent, topic: "文档", renamed: true, reason: "归类", stage: .grouped,
                previousFolder: "")
        }
        let preview = try await service.previewAI(.init(summary: "整理", directories: actions, files: requests),
                                                  contextID: context.id, records: records)
        let plan = try await service.applyAI(preview.id)
        XCTAssertEqual(plan.status, .complete, plan.error ?? "")
        let model = ArchiveViewModel(defaults: defaults)
        await model.bootstrap(service: service)
        XCTAssertEqual(model.screen, .dashboard)
        XCTAssertNotNil(model.workspaceScope)
        return Fixture(workspace: workspace, database: database, service: service, model: model, defaults: defaults, plan: plan)
    }

    func testEmptyFolderOnlyCanBeReviewedCancelledReopenedAndRestoredOnce() async throws {
        let f = try await fixture(.removedEmptyFolder)
        let empty = f.workspace.appending(path: "Empty")
        let first = try f.review()
        XCTAssertFalse(f.model.canInspectWorkspace)
        XCTAssertNil(f.model.reviewBatch(first.batch))
        XCTAssertEqual(first.batch.actions, [.directory(try XCTUnwrap(f.plan.directories.first))])
        XCTAssertFalse(ArchiveFileSystem.exists(empty))
        f.model.cancelBatchReview(first)
        let second = try f.review()
        await f.model.confirmBatch(first)
        XCTAssertTrue(f.model.canConfirmBatch(second))
        XCTAssertFalse(ArchiveFileSystem.exists(empty))
        await f.model.confirmBatch(second)
        XCTAssertTrue(try ArchiveDirectoryFileSystem.isEmpty(empty))
        XCTAssertTrue(f.model.batches.isEmpty)
        XCTAssertTrue(f.model.canInspectWorkspace)
        await f.model.confirmBatch(second)
        XCTAssertEqual(f.model.activity, .idle)
        XCTAssertFalse(f.model.isWatching)
    }

    // Leave the scope of the first service so that it releases its exclusive journal lock.
    private func undoLastFileAndClose() async throws -> (workspace: URL, database: URL, defaults: UserDefaults, plan: ArchiveAIPlan) {
        let f = try await fixture()
        let last = try XCTUnwrap(f.plan.files.last)
        let entry = try XCTUnwrap(f.model.entries.first { $0.path == last.destination.path })
        let review = try f.review()
        await f.model.undoFile(entry)
        f.model.request(.undo, paths: [entry.path])
        XCTAssertNil(f.model.pendingAction)
        XCTAssertTrue(ArchiveFileSystem.exists(last.destination))
        f.model.cancelBatchReview(review)
        await f.model.undoFile(entry)
        XCTAssertTrue(ArchiveFileSystem.exists(last.source))
        XCTAssertEqual(f.model.state.operations.last?.status, .undone)
        XCTAssertEqual(f.model.state.ai?.plans.first?.files.last?.status, .complete)
        return (f.workspace, f.database, f.defaults, f.plan)
    }

    func testSingleUndoSurvivesDatabaseReloadAndDoesNotBlockTheRestOfTheBatch() async throws {
        let f = try await undoLastFileAndClose()
        let model = ArchiveViewModel(defaults: f.defaults)
        await model.bootstrap(service: try ArchiveService(directory: f.database))
        let remaining = try XCTUnwrap(model.batches.first)
        XCTAssertEqual(remaining.alreadyUndone, 1)
        XCTAssertEqual(remaining.actions.count, 3)
        let request = try XCTUnwrap(model.reviewBatch(remaining))
        await model.confirmBatch(request)
        XCTAssertEqual(model.activity, .idle)
        XCTAssertTrue(model.batches.isEmpty)
        XCTAssertFalse(ArchiveFileSystem.exists(f.workspace.appending(path: "Docs")))
        XCTAssertTrue(try ArchiveDirectoryFileSystem.isEmpty(f.workspace.appending(path: "Empty")))
        for file in f.plan.files {
            XCTAssertEqual(try Data(contentsOf: file.source), Data(file.source.lastPathComponent.utf8))
            XCTAssertEqual(model.state.files?[file.source.path]?.path, file.source.path)
            XCTAssertEqual(model.state.settled?[file.source.path], file.fingerprint)
            XCTAssertNil(model.state.files?[file.destination.path])
        }
    }

    func testSecondStepCollisionStopsBeforeFoldersAndRetryOnlyRunsTheRemainder() async throws {
        let f = try await fixture()
        let blocked = try XCTUnwrap(f.plan.files.first)
        let success = try XCTUnwrap(f.plan.files.last)
        let request = try f.review()
        try Data("occupied".utf8).write(to: blocked.source)
        await f.model.confirmBatch(request)
        guard case .failed(let failure) = f.model.activity else { return XCTFail("应在原位置被占用时停止") }
        XCTAssertTrue(failure.contains("已撤销 1 项"))
        XCTAssertEqual(try Data(contentsOf: blocked.source), Data("occupied".utf8))
        XCTAssertTrue(ArchiveFileSystem.exists(blocked.destination))
        XCTAssertTrue(ArchiveFileSystem.exists(success.source))
        XCTAssertFalse(ArchiveFileSystem.exists(f.workspace.appending(path: "Empty")))
        let retry = try f.review()
        XCTAssertEqual(retry.batch.alreadyUndone, 1)
        XCTAssertEqual(retry.batch.actions.first, .file(blocked))
        try FileManager.default.removeItem(at: blocked.source)
        await f.model.confirmBatch(retry)
        XCTAssertTrue(f.model.batches.isEmpty)
        XCTAssertTrue(f.model.state.operations.allSatisfy { $0.status == .undone })
        XCTAssertTrue(try ArchiveDirectoryFileSystem.isEmpty(f.workspace.appending(path: "Empty")))
        XCTAssertFalse(ArchiveFileSystem.exists(f.workspace.appending(path: "Docs")))
    }

    func testFolderRemovalPreservesNewContentsAndOffersOnlyUnfinishedStep() async throws {
        let f = try await fixture()
        let request = try f.review()
        let marker = f.workspace.appending(path: "Docs/.hidden")
        try Data("keep".utf8).write(to: marker)
        await f.model.confirmBatch(request)
        XCTAssertEqual(try Data(contentsOf: marker), Data("keep".utf8))
        let remaining = try f.review()
        XCTAssertEqual(remaining.batch.alreadyUndone, 3)
        XCTAssertEqual(remaining.batch.actions, [.directory(try XCTUnwrap(f.plan.directories.first))])
        try FileManager.default.removeItem(at: marker)
        await f.model.confirmBatch(remaining)
        XCTAssertTrue(f.model.batches.isEmpty)
        XCTAssertFalse(ArchiveFileSystem.exists(f.workspace.appending(path: "Docs")))
    }

    func testMovedFolderReturnsWithItsCurrentChildren() async throws {
        let f = try await fixture(.movedFolder)
        let child = f.workspace.appending(path: "New/extra.txt")
        try Data("extra".utf8).write(to: child)
        let request = try f.review()
        await f.model.confirmBatch(request)
        XCTAssertEqual(f.model.activity, .idle)
        XCTAssertTrue(f.model.batches.isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.workspace.appending(path: "Old/extra.txt")), Data("extra".utf8))
        XCTAssertFalse(ArchiveFileSystem.exists(child))
    }

    func testChangedJournalAtServiceRefusesEntireRequestAndReloadsRemainingActions() async throws {
        let f = try await fixture()
        let request = try f.review()
        let first = try XCTUnwrap(f.plan.files.first)
        let last = try XCTUnwrap(f.plan.files.last)
        try await f.service.undo(first.id)
        await f.model.confirmBatch(request)
        guard case .failed(let failure) = f.model.activity else { return XCTFail("日志已变化，不能静默减项执行") }
        XCTAssertTrue(failure.contains("重新核对"))
        XCTAssertFalse(failure.contains("已撤销 1 项"))
        XCTAssertTrue(ArchiveFileSystem.exists(last.destination))
        XCTAssertFalse(ArchiveFileSystem.exists(last.source))
        XCTAssertEqual(f.model.batches.first?.alreadyUndone, 1)
        XCTAssertFalse(f.model.isReviewingBatch)
    }

    func testEditedFileStopsBeforeAnyRestore() async throws {
        let f = try await fixture()
        let request = try f.review()
        let last = try XCTUnwrap(f.plan.files.last)
        try Data("edited".utf8).write(to: last.destination)
        await f.model.confirmBatch(request)
        guard case .failed = f.model.activity else { return XCTFail("文件指纹变化时不应恢复") }
        XCTAssertEqual(try Data(contentsOf: last.destination), Data("edited".utf8))
        XCTAssertTrue(f.plan.files.allSatisfy { !ArchiveFileSystem.exists($0.source) })
        XCTAssertTrue(f.model.state.operations.allSatisfy { $0.status == .complete })
        XCTAssertFalse(ArchiveFileSystem.exists(f.workspace.appending(path: "Empty")))
    }

    func testRevisionChangeAndNewExclusionsInvalidateTheReview() async throws {
        let f = try await fixture()
        let request = try f.review()
        f.model.setWatching(false)
        XCTAssertFalse(f.model.canConfirmBatch(request))
        await f.model.confirmBatch(request)
        let pending = try f.review()
        var config = f.model.state.configuration
        config.exclusionRules = .init(extensions: ["txt"])
        try await f.service.configure(config)
        await f.model.confirmBatch(pending)
        XCTAssertFalse(f.model.isReviewingBatch)
        XCTAssertNil(f.model.workspaceScope)
        XCTAssertNil(f.model.reviewBatch(request.batch))
        XCTAssertTrue(f.plan.files.allSatisfy { ArchiveFileSystem.exists($0.destination) })
        XCTAssertFalse(ArchiveFileSystem.exists(f.workspace.appending(path: "Empty")))
    }

    func testReplacedWorkspaceAtTheSamePathCannotReceiveRestoredFolder() async throws {
        let f = try await fixture(.removedEmptyFolder)
        let request = try f.review()
        let previous = f.workspace.deletingLastPathComponent().appending(path: "previous", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: f.workspace, to: previous)
        try FileManager.default.createDirectory(at: f.workspace, withIntermediateDirectories: false)
        await f.model.confirmBatch(request)
        XCTAssertTrue(try ArchiveDirectoryFileSystem.isEmpty(f.workspace))
        XCTAssertTrue(try ArchiveDirectoryFileSystem.isEmpty(previous))
        let state = await f.service.snapshot()
        XCTAssertEqual(state.ai?.plans.first?.directories.first?.status, .complete)
    }
}
