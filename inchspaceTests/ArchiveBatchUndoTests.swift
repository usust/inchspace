import Foundation
import XCTest
@testable import inchspace

@MainActor
final class ArchiveBatchUndoTests: XCTestCase {
    private let root = URL(filePath: "/tmp/inchspace-archive-batch", directoryHint: .isDirectory)

    private func workspace(canCreate: Bool = true, canRemoveEmpty: Bool = true) -> ArchiveFolder {
        ArchiveFolder(role: .workspace, url: root, bookmark: Data([1, 2, 3]),
                      directoryPermission: ArchiveDirectoryPermission(canCreate: canCreate, canRemoveEmpty: canRemoveEmpty))
    }

    private func configuration(_ folder: ArchiveFolder, excluded: URL? = nil) -> ArchiveConfiguration {
        var folders = [folder]
        if let excluded { folders.append(ArchiveFolder(role: .excluded, url: excluded, bookmark: Data([4]))) }
        return ArchiveConfiguration(folders: folders)
    }

    private func fingerprint(_ value: Int64 = 1) -> ArchiveFingerprint {
        ArchiveFingerprint(device: 1, inode: UInt64(value), size: value, modifiedSeconds: value,
                           modifiedNanoseconds: 0, sha256: "hash-0-0")
    }

    private func file(
        _ name: String,
        status: ArchiveOperationStatus = .complete,
        root folder: URL? = nil,
        destinationName: String? = nil,
        id: UUID = UUID()
    ) -> ArchiveOperation {
        let base = folder ?? root
        let source = base.appending(path: name, directoryHint: .notDirectory)
        let destination = base.appending(path: destinationName ?? "organized-" + name, directoryHint: .notDirectory)
        return ArchiveOperation(id: id, suggestionID: UUID(), source: source, destination: destination,
                                fingerprint: fingerprint(Int64(name.utf8.count)),
                                staging: source.deletingLastPathComponent().appending(path: ".staging"),
                                undoStaging: destination.deletingLastPathComponent().appending(path: ".undo-staging"),
                                status: status, undoRequested: false, error: nil, reason: "fixture", sourceRole: .workspace)
    }

    private func directory(
        _ action: ArchiveDirectoryActionKind,
        target: String,
        source: String? = nil,
        status: ArchiveOperationStatus = .complete,
        root folder: ArchiveFolder,
        id: UUID = UUID()
    ) -> ArchiveDirectoryOperation {
        ArchiveDirectoryOperation(id: id, action: action, rootID: folder.id.uuidString,
                                  target: folder.url.appending(path: target, directoryHint: .isDirectory), reason: "fixture",
                                  originalIdentity: ArchiveDirectoryIdentity(device: 1, inode: 1, permissions: 0o755),
                                  resultingIdentity: ArchiveDirectoryIdentity(device: 1, inode: 2, permissions: 0o755),
                                  status: status, error: nil,
                                  source: source.map { folder.url.appending(path: $0, directoryHint: .isDirectory) })
    }

    private func state(
        _ folder: ArchiveFolder,
        plans: [ArchiveAIPlan],
        operations: [ArchiveOperation] = [],
        excluded: URL? = nil
    ) -> ArchiveState {
        var state = ArchiveState()
        state.configuration = configuration(folder, excluded: excluded)
        state.ai = ArchiveAIState(plans: plans)
        state.operations = operations
        return state
    }

    private func plan(
        id: UUID = UUID(),
        date: Date = Date(timeIntervalSince1970: 100),
        files: [ArchiveOperation] = [],
        directories: [ArchiveDirectoryOperation] = [],
        status: ArchiveOperationStatus = .complete
    ) -> ArchiveAIPlan {
        ArchiveAIPlan(id: id, contextID: UUID(), version: 1, createdAt: date, summary: "fixture",
                      directories: directories, files: files, status: status)
    }

    private func assertBlocked(_ state: ArchiveState, file: StaticString = #filePath, line: UInt = #line) {
        let result = ArchiveBatchUndo.batches(in: state)
        XCTAssertEqual(result.count, 1, file: file, line: line)
        XCTAssertEqual(result.first?.actions, [], file: file, line: line)
        XCTAssertNotNil(result.first?.issue, file: file, line: line)
    }

    func testActionsUseLatestRecordsAndKeepFileThenReverseDirectoryOrder() {
        let folder = workspace()
        let first = file("first")
        let second = file("second")
        let create = directory(.create, target: "Created", root: folder)
        let move = directory(.move, target: "Moved", source: "Source", root: folder)
        let remove = directory(.removeEmpty, target: "Removed", root: folder)
        let batch = plan(files: [first, second], directories: [create, move, remove])
        let result = ArchiveBatchUndo.batches(in: state(folder, plans: [batch], operations: [first, second]))
        XCTAssertEqual(result.count, 1)
        guard let output = result.first else { return }
        XCTAssertEqual(output.actions.map { action in
            switch action {
            case .file(let operation): return operation.id
            case .directory(let operation): return operation.id
            }
        }, [second.id, first.id, remove.id, move.id, create.id])
        XCTAssertNil(output.issue)
        XCTAssertEqual(output.alreadyUndone, 0)
        XCTAssertEqual(output.skipped, 0)
    }

    func testSingleUndoUsesCurrentOperationAndCountsUndoneAndSkipped() {
        let folder = workspace()
        var undone = file("undone")
        var skipped = file("skipped")
        let current = file("current")
        let batch = plan(files: [undone, skipped, current], status: .needsReview)
        undone.status = .undone
        undone.undoRequested = true
        skipped.status = .needsReview
        skipped.error = "interrupted"
        let state = self.state(folder, plans: [batch], operations: [undone, skipped, current])
        let result = ArchiveBatchUndo.batches(in: state)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.actions.count, 1)
        XCTAssertEqual(result.first?.alreadyUndone, 1)
        XCTAssertEqual(result.first?.skipped, 1)
        if case .file(let action)? = result.first?.actions.first {
            XCTAssertEqual(action.id, current.id)
            XCTAssertEqual(action, current)
        } else {
            XCTFail("Expected current file action")
        }
    }

    func testAllUndoneOrSkippedBatchesAreFiltered() {
        let folder = workspace()
        let undone = file("undone", status: .undone)
        let skipped = file("skipped", status: .notExecuted)
        let first = plan(date: Date(timeIntervalSince1970: 200), files: [undone])
        let second = plan(date: Date(timeIntervalSince1970: 100), files: [skipped])
        let result = ArchiveBatchUndo.batches(in: state(folder, plans: [first, second], operations: [undone, skipped]))
        XCTAssertTrue(result.isEmpty)
    }

    func testIncompleteOrMissingRecordsBlockWithEmptyActions() {
        let folder = workspace()
        let ready = file("ready")
        var operation = file("missing")
        let batch = plan(files: [operation, ready])
        assertBlocked(state(folder, plans: [batch], operations: [ready]))
        operation.undoRequested = true
        assertBlocked(state(folder, plans: [batch], operations: [operation, ready]))
        operation.undoRequested = false
        for status in [ArchiveOperationStatus.planned, .undoPlanned] {
            operation.status = status
            assertBlocked(state(folder, plans: [batch], operations: [operation, ready]))
            let pending = directory(.removeEmpty, target: "pending", status: status, root: folder)
            assertBlocked(state(folder, plans: [plan(files: [ready], directories: [pending])], operations: [ready]))
        }
    }

    func testChangedRecordAndDuplicateJournalIDAreUnsafe() {
        let folder = workspace()
        let planned = file("changed")
        var changed = planned
        changed.destination = root.appendingPathComponent("different")
        let batch = plan(files: [planned])
        var state = self.state(folder, plans: [batch], operations: [changed, changed])
        assertBlocked(state)
        XCTAssertFalse(ArchiveBatchUndo.batches(in: state).first?.issue?.contains("different") == true)
        state.operations = [changed]
        assertBlocked(state)
        state.operations = [planned, planned]
        assertBlocked(state)
        state.operations = [planned]
        state.ai?.plans[0].files.append(planned)
        assertBlocked(state)
        let dir = directory(.removeEmpty, target: "deleted", root: folder)
        assertBlocked(self.state(folder, plans: [plan(directories: [dir, dir])]))
    }

    func testPathsPermissionsAndExclusionsNeverLeakUnsafeActions() {
        let excluded = root.appendingPathComponent("Excluded")
        let folder = workspace(canCreate: false, canRemoveEmpty: false)
        let unsafe = file("unsafe", root: URL(fileURLWithPath: "/tmp/outside"))
        let inExcluded = file("excluded", root: excluded)
        let batch = plan(files: [unsafe, inExcluded])
        let fixture = state(folder, plans: [batch], operations: [unsafe, inExcluded], excluded: excluded)
        assertBlocked(fixture)
        let issue = ArchiveBatchUndo.batches(in: fixture).first?.issue
        XCTAssertFalse(issue?.contains("outside") == true)
        XCTAssertFalse(issue?.contains("Excluded") == true)
        assertBlocked(state(folder, plans: [plan(files: [inExcluded])], operations: [inExcluded], excluded: excluded))
    }

    func testAPlanMixingExternalAndWorkspaceRecordsIsNeverSilentlyReduced() {
        let folder = workspace()
        let inside = file("inside")
        let outside = file("outside", root: URL(fileURLWithPath: "/tmp/not-workspace"))
        let batch = plan(files: [inside, outside])
        let fixture = state(folder, plans: [batch], operations: [inside, outside])
        assertBlocked(fixture)
        XCTAssertFalse(ArchiveBatchUndo.batches(in: fixture).first?.issue?.contains("not-workspace") == true)
        var foreign = workspace()
        foreign.url = URL(filePath: "/tmp/foreign", directoryHint: .isDirectory)
        let unrelated = directory(.removeEmpty, target: "elsewhere", root: foreign)
        assertBlocked(state(folder, plans: [plan(files: [inside], directories: [unrelated])], operations: [inside]))
    }

    func testDirectoryIdentityAndPermissionRequirementsAreCheckedWithoutDiskAccess() {
        let folder = workspace()
        var move = directory(.move, target: "Moved", source: "Source", root: folder)
        move.resultingIdentity = nil
        var create = directory(.create, target: "Created", root: folder)
        create.resultingIdentity = nil
        var remove = directory(.removeEmpty, target: "Removed", root: folder)
        remove.originalIdentity = nil
        for missing in [move, create, remove] {
            assertBlocked(state(folder, plans: [plan(directories: [missing])]))
        }
    }

    func testDirectoryWithoutSourceOutsideWorkspaceIsHidden() {
        let folder = workspace()
        var foreign = workspace()
        foreign.url = URL(filePath: "/tmp/foreign", directoryHint: .isDirectory)
        for kind in [ArchiveDirectoryActionKind.create, .removeEmpty] {
            let batch = plan(directories: [directory(kind, target: "Foreign", root: foreign)])
            XCTAssertTrue(ArchiveBatchUndo.batches(in: state(folder, plans: [batch, batch])).isEmpty)
        }
    }

    func testDuplicatePlanIDProducesOneIssueBatch() {
        let folder = workspace()
        let operation = file("same")
        let id = UUID()
        let first = plan(id: id, date: Date(timeIntervalSince1970: 200), files: [operation])
        let second = plan(id: id, date: Date(timeIntervalSince1970: 100), files: [operation])
        assertBlocked(state(folder, plans: [first, second], operations: [operation]))
        assertBlocked(state(folder, plans: [plan(id: id, date: Date(timeIntervalSince1970: 300)), second], operations: [operation]))
    }

    func testAuthorizedWorkspaceMustBeTheOnlyBookmarkedLocalRoot() {
        let folder = workspace()
        let operation = file("same")
        var state = self.state(folder, plans: [plan(files: [operation])], operations: [operation])
        state.configuration.folders[0].bookmark = nil
        assertBlocked(state)
        state.configuration.folders[0].bookmark = Data()
        assertBlocked(state)
        var duplicate = self.state(folder, plans: [plan(files: [operation])], operations: [operation])
        duplicate.configuration.folders.append(ArchiveFolder(role: .library, url: root.appendingPathComponent("Library"), bookmark: Data([8])))
        assertBlocked(duplicate)
    }

    func testUnrelatedBatchIsOmittedAndInvalidWorkspaceRetainsIssueWithoutPaths() {
        let folder = workspace()
        let unrelated = file("unrelated", root: URL(fileURLWithPath: "/tmp/elsewhere"))
        XCTAssertTrue(ArchiveBatchUndo.batches(in: state(folder, plans: [plan(files: [unrelated])], operations: [unrelated])).isEmpty)

        let duplicateWorkspace = ArchiveConfiguration(folders: [folder, workspace()])
        var invalid = ArchiveState()
        invalid.configuration = duplicateWorkspace
        invalid.ai = ArchiveAIState(plans: [plan(files: [unrelated])])
        assertBlocked(invalid)
        XCTAssertFalse(ArchiveBatchUndo.batches(in: invalid).first?.issue?.contains("elsewhere") == true)
    }

    func testEqualityIgnoresUnrelatedStateAndPlanPresentationFields() {
        let folder = workspace()
        let operation = file("same")
        let firstPlan = plan(date: Date(timeIntervalSince1970: 100), files: [operation], status: .needsReview)
        let first = state(folder, plans: [firstPlan], operations: [operation])
        var second = first
        second.version = 99
        second.rules = [ArchiveRule(directory: root, aliases: [], keywords: [], extensions: [:], evidence: [])]
        second.operations.append(file("unrelated", root: URL(fileURLWithPath: "/tmp/elsewhere")))
        second.ai?.plans[0].summary = "changed presentation only"
        XCTAssertEqual(ArchiveBatchUndo.batches(in: first), ArchiveBatchUndo.batches(in: second))
    }

    func testPhysicalTemporaryWorkspaceSupportsAllActionTypesWithoutMutatingFiles() throws {
        let temporary = try ArchiveFileSystem.physicalFolder(FileManager.default.temporaryDirectory)
        var folder = workspace()
        folder.url = temporary.appending(path: UUID().uuidString + " 记录 %", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let file = file("测试 #.md", root: folder.url, destinationName: "整理/测试 #.md")
        let created = directory(.create, target: "整理", root: folder)
        let removed = directory(.removeEmpty, target: "已删除", root: folder)
        let moved = directory(.move, target: "现在", source: "以前", root: folder)
        try FileManager.default.createDirectory(at: created.target, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: moved.target, withIntermediateDirectories: false)
        let contents = Data("fixture".utf8)
        try contents.write(to: file.destination)

        let latest = plan(date: Date(timeIntervalSince1970: 300), files: [file], directories: [created])
        let middle = plan(date: Date(timeIntervalSince1970: 200), directories: [moved])
        let oldest = plan(directories: [removed])
        let result = ArchiveBatchUndo.batches(in: state(folder, plans: [oldest, latest, middle], operations: [file]))
        XCTAssertEqual(result.map(\.id), [latest.id, middle.id, oldest.id])
        XCTAssertEqual(result.map(\.actions), [[.file(file), .directory(created)], [.directory(moved)], [.directory(removed)]])
        XCTAssertTrue(result.allSatisfy { $0.issue == nil })
        XCTAssertEqual(try Data(contentsOf: file.destination), contents)
        XCTAssertTrue(ArchiveFileSystem.exists(moved.target))
        XCTAssertFalse(ArchiveFileSystem.exists(removed.target))
        XCTAssertFalse(ArchiveFileSystem.exists(file.source))
    }

    func testPermissionDependsOnUndoActionAndNeverBlocksFileOnlyUndo() {
        for (canCreate, canRemove) in [(true, false), (false, true), (false, false)] {
            let folder = workspace(canCreate: canCreate, canRemoveEmpty: canRemove)
            let ready = file("plain")
            let batch = plan(files: [ready])
            XCTAssertEqual(ArchiveBatchUndo.batches(in: state(folder, plans: [batch], operations: [ready])).first?.actions,
                           [.file(ready)])
            for (operation, allowed) in [
                (directory(.create, target: "New", root: folder), canRemove),
                (directory(.removeEmpty, target: "Removed", root: folder), canCreate),
                (directory(.move, target: "New", source: "Old", root: folder), canCreate)
            ] {
                let fixture = state(folder, plans: [plan(directories: [operation])])
                if allowed {
                    XCTAssertEqual(ArchiveBatchUndo.batches(in: fixture).first?.actions, [.directory(operation)])
                } else {
                    assertBlocked(fixture)
                }
            }
        }
    }

    func testScopeRequiresPlainAbsoluteLocalPathsAndProperStagingParents() throws {
        let folder = workspace()
        let ready = file("plain")
        let invalid = ["file://server\(root.path)/foreign", "file://\(root.path)/../escape",
                       "file://\(root.path)/%2E%2e/escape", "file://\(root.path)/./file",
                       "file://\(root.path)//child", "file://\(root.path)/a%2Fb", "file://\(root.path)/a%00",
                       "file://\(root.path)/%FF", "file://\(root.path)/name?x", "file://\(root.path)/name#x",
                       "file:///", "https://localhost\(root.path)/file"]
        for string in invalid {
            let bad = try XCTUnwrap(URL(string: string))
            var operation = ready
            operation.source = bad
            assertBlocked(state(folder, plans: [plan(files: [operation])], operations: [operation]))
            var directory = directory(.create, target: "Existing", root: folder)
            directory.target = bad
            assertBlocked(state(folder, plans: [plan(directories: [directory])]))
            var badWorkspace = folder
            badWorkspace.url = bad
            assertBlocked(state(badWorkspace, plans: [plan(files: [ready])], operations: [ready]))
        }
        for path in [root, ready.destination] {
            var operation = ready
            operation.source = path
            assertBlocked(state(folder, plans: [plan(files: [operation])], operations: [operation]))
        }
        for key in [\ArchiveOperation.staging, \.undoStaging] {
            var operation = ready
            operation[keyPath: key] = root.appending(path: "other/.staging")
            assertBlocked(state(folder, plans: [plan(files: [operation])], operations: [operation]))
        }
        var moved = directory(.move, target: "Target", source: "Source", root: folder)
        moved.source = root
        assertBlocked(state(folder, plans: [plan(directories: [moved])]))
        moved.target = root
        moved.source = root.appending(path: "source")
        assertBlocked(state(folder, plans: [plan(directories: [moved])]))
    }

    func testExclusionsProtectMoveEndpointsAndDescendantsAndRemovedFoldersCanOnlyBeRestoredInScope() {
        let folder = workspace()
        let move = directory(.move, target: "New/Moved", source: "Old/Original", root: folder)
        let create = directory(.create, target: "New/Moved", root: folder)
        let remove = directory(.removeEmpty, target: "New/Moved", root: folder)
        for excluded in ["OLD", "old/Original", "Old/Original/hidden", "New", "New/Moved", "New/MOVED/hidden"] {
            let exclusion = root.appending(path: excluded, directoryHint: .isDirectory)
            assertBlocked(state(folder, plans: [plan(directories: [move])], excluded: exclusion))
            if excluded.hasPrefix("New") {
                assertBlocked(state(folder, plans: [plan(directories: [create])], excluded: exclusion))
                if !excluded.hasSuffix("hidden") {
                    assertBlocked(state(folder, plans: [plan(directories: [remove])], excluded: exclusion))
                }
            }
        }
        let ready = file("file.txt", destinationName: "new.pdf")
        var fixture = state(folder, plans: [plan(files: [ready])], operations: [ready])
        for rules in [ArchiveExclusionRules(extensions: ["txt"]), ArchiveExclusionRules(extensions: ["pdf"]),
                      ArchiveExclusionRules(keywords: ["new"]), ArchiveExclusionRules(maxBytes: 1)] {
            fixture.configuration.exclusionRules = rules
            assertBlocked(fixture)
        }
        fixture.configuration.exclusionRules = ArchiveExclusionRules(maxBytes: ready.fingerprint.size)
        XCTAssertEqual(ArchiveBatchUndo.batches(in: fixture).first?.actions, [.file(ready)])
    }

    func testConfirmationSnapshotChangesForSameLengthReplacementAndCurrentError() {
        let folder = workspace()
        let ready = file("plain")
        let original = state(folder, plans: [plan(files: [ready])], operations: [ready])
        let reviewed = ArchiveBatchUndo.batches(in: original)
        XCTAssertEqual(reviewed.first?.actions, [.file(ready)])
        var replaced = original
        replaced.operations[0].fingerprint = fingerprint(90)
        replaced.ai?.plans[0].files[0] = replaced.operations[0]
        XCTAssertNotEqual(ArchiveBatchUndo.batches(in: replaced), reviewed)
        var moved = original
        moved.operations[0].destination = root.appending(path: "changed")
        moved.ai?.plans[0].files[0] = moved.operations[0]
        XCTAssertNotEqual(ArchiveBatchUndo.batches(in: moved), reviewed)
        var failedOnce = original
        failedOnce.operations[0].error = "retry"
        let retry = ArchiveBatchUndo.batches(in: failedOnce)
        XCTAssertEqual(retry.first?.actions, [.file(failedOnce.operations[0])])
        XCTAssertNotEqual(retry, reviewed)
    }
}
