import Darwin
import Foundation
import XCTest
@testable import inchspace

@MainActor
final class AIChatArchiveToolsTests: XCTestCase {
    private let root: URL = {
        let temporary = FileManager.default.temporaryDirectory
        guard let physical = realpath(temporary.path, nil) else { preconditionFailure("临时目录不可用") }
        defer { free(physical) }
        return URL(fileURLWithPath: String(cString: physical), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }()
    private let suite = "AIChatArchiveTests.\(UUID())"
    private var workspace: URL { root.appendingPathComponent("private-workspace", isDirectory: true) }
    private let keys = Keys()
    private var reviews = 0

    private final class Keys: TerminalAIKeyStore {
        var reads = 0
        func apiKey(account: String) throws -> String { reads += 1; return "" }
        func saveAPIKey(_ key: String, account: String) throws { XCTFail() }
        func deleteAPIKey(account: String) throws { XCTFail() }
    }

    private struct Fixture {
        let tools: AIChatArchiveTools
        let service: ArchiveService
        let settings: TerminalAISettings
        let defaults: UserDefaults
    }

    private func fixture(consent: Bool = true, bookmark: Bool = true, watching: Bool = false,
                         paired: Bool = true, removedFolder: Bool = false) async throws -> Fixture {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "archive.autopilot.onboarded")
        defaults.set(consent, forKey: "archive.autopilot.aiConsent")
        defaults.set(watching, forKey: "archive.autopilot.watching")
        addTeardownBlock { [suite, root] in
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let service = try ArchiveService(directory: root.appendingPathComponent("state", isDirectory: true))
        let folder = ArchiveFolder(role: .workspace, url: workspace,
                                   bookmark: bookmark ? try SecurityScopedBookmarkService.makeWritableBookmark(for: workspace) : nil,
                                   directoryPermission: .init(canCreate: true, canRemoveEmpty: true))
        try await service.configure(.init(folders: [folder], stableSeconds: 0))
        if removedFolder {
            try FileManager.default.createDirectory(at: workspace.appending(path: "Empty"), withIntermediateDirectories: false)
            let context = try await service.prepareContext(paths: [])
            let action = ArchiveAIDirectoryRequest(action: .removeEmpty, rootID: folder.id.uuidString,
                                                   relativePath: "Empty", reason: "清理")
            let preview = try await service.previewAI(.init(summary: "整理", directories: [action], files: []), contextID: context.id)
            let plan = try await service.applyAI(preview.id)
            XCTAssertEqual(plan.status, .complete)
        }
        let planner = ArchiveStagePlanner(audit: { _ in .init(folders: []) }, review: { [weak self] request in
            self?.reviews += 1
            return Dictionary(uniqueKeysWithValues: request.files.map {
                ($0.file.id, ArchiveFileDecision(proposedName: "Invoice_2026.txt", folder: $0.folder))
            })
        }, group: { _ in .init(summary: nil, groups: []) }, nest: { _ in .init(summary: nil, groups: [], renames: []) })
        let model = ArchiveViewModel(defaults: defaults, planner: planner)
        let settings = TerminalAISettings(defaults: defaults, keyStore: keys)
        try settings.apply(.init(service: .custom, baseURL: "https://archive.invalid/v1", model: "private-planner"), apiKeyDraft: "")
        model.attach(settings: settings)
        if paired {
            defaults.set(folder.id.uuidString, forKey: "archive.autopilot.consentWorkspace")
            defaults.set(try XCTUnwrap(model.archiveModelDisclosure), forKey: "archive.autopilot.consentProvider")
        }
        keys.reads = 0
        await model.bootstrap(service: service)
        XCTAssertTrue(model.isReady)
        if watching { try await waitForIdle(model) }
        return .init(tools: AIChatArchiveTools(model: model), service: service, settings: settings, defaults: defaults)
    }

    private func stale(_ tools: AIChatArchiveTools, _ tool: AIChatTool, _ target: AIChatToolTarget?) async throws {
        do {
            _ = try await tools.execute(tool, target: target)
            XCTFail("不应接受失效、缺失或不匹配的授权")
        } catch AIChatToolError.staleTarget {}
    }

    private func waitForIdle(_ model: ArchiveViewModel) async throws {
        for _ in 0..<500 {
            if !model.isRunning { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        model.cancelRun()
        XCTFail("归档未按时停止")
    }

    func testUnloadedStatusNeverBootstrapsOrStartsAnArchive() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tools = AIChatArchiveTools(model: ArchiveViewModel(defaults: defaults))
        let status = try await tools.execute(.archiveStatus, target: nil)
        XCTAssertTrue(status.summary.contains("尚未载入"))
        XCTAssertFalse(tools.model.isReady)
        XCTAssertFalse(tools.model.isWatching)
        XCTAssertTrue(try tools.targets(for: .archivePreview).isEmpty)
        XCTAssertNotNil(tools.unavailableReason(for: .archiveOrganize))
    }

    func testOnboardingFlagAloneNeverAuthorizesReadsOrChanges() async throws {
        let f = try await fixture(consent: false)
        for tool in [AIChatTool.archiveOrganize, .archivePreview, .archiveCancel, .archivePause] {
            XCTAssertTrue(try f.tools.targets(for: tool).isEmpty)
        }
        XCTAssertEqual(keys.reads, 0)
    }

    func testLegacyUnpairedArchiveConsentRequiresConfirmationEvenWithValidModel() async throws {
        let f = try await fixture(watching: true, paired: false)
        let model = f.tools.model
        XCTAssertEqual(model.screen, .dashboard)
        XCTAssertFalse(model.isWatching)
        XCTAssertFalse(model.hasArchiveConsent)
        XCTAssertTrue(model.isModelConfigured)
        XCTAssertTrue(try f.tools.targets(for: .archiveOrganize).isEmpty)
        XCTAssertTrue(try f.tools.targets(for: .archivePreview).isEmpty)
        let summary = try await f.tools.execute(.archiveStatus, target: nil)
        XCTAssertTrue(summary.summary.contains("授权"))
        XCTAssertEqual(keys.reads, 0)
        f.defaults.set(model.archiveModelDisclosure, forKey: "archive.autopilot.consentProvider")
        XCTAssertFalse(model.hasArchiveConsent)
        f.defaults.set(UUID().uuidString, forKey: "archive.autopilot.consentWorkspace")
        XCTAssertFalse(model.hasArchiveConsent)
        model.finishOnboarding(watching: false)
        try await waitForIdle(model)
        XCTAssertTrue(model.hasArchiveConsent)
        XCTAssertFalse(model.isWatching)
    }

    func testPairedArchiveKeepsWatcherOnFailedSwapAndClearsConsentOnBrowseOnlySwap() async throws {
        let f = try await fixture(watching: true)
        let model = f.tools.model
        defer { model.setWatching(false) }
        XCTAssertTrue(model.hasArchiveConsent)
        XCTAssertTrue(model.isWatching)
        await model.adopt(root.appending(path: "absent"))
        XCTAssertTrue(model.isWatching)
        XCTAssertTrue(model.hasArchiveConsent)
        XCTAssertEqual(model.workspace?.url.path, workspace.path)
        let replacement = root.appending(path: "replacement")
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
        await model.adopt(replacement)
        XCTAssertFalse(model.isWatching)
        XCTAssertFalse(model.hasArchiveConsent)
        XCTAssertEqual(model.workspace?.url.path, replacement.path, "\(model.activity)")
        XCTAssertTrue(try f.tools.targets(for: .archivePreview).isEmpty)
    }

    func testMissingBookmarkCannotFallBackToBarePath() async throws {
        let f = try await fixture(bookmark: false)
        XCTAssertTrue(try f.tools.targets(for: .archivePreview).isEmpty)
        XCTAssertTrue(try f.tools.targets(for: .archiveOrganize).isEmpty)
        XCTAssertEqual(keys.reads, 0)
    }

    func testPreviewIsMetadataOnlyBoundToOneWorkspaceAndDoesNotTouchJournal() async throws {
        let f = try await fixture()
        let target = try XCTUnwrap(f.tools.targets(for: .archivePreview).first)
        XCTAssertTrue(target.detail.contains(workspace.path))
        XCTAssertFalse(target.detail.contains("private-planner"))
        if case .archive(let snapshot, _) = target { XCTAssertNil(snapshot.disclosure) }
        for name in ["private-file.txt", "private.tmp", ".private.txt"] {
            try Data("private-content".utf8).write(to: workspace.appending(path: name))
        }
        let other = root.appending(path: "private-outside.txt")
        try Data().write(to: other)
        try FileManager.default.createSymbolicLink(at: workspace.appending(path: "link"), withDestinationURL: other)
        let preview = try await f.tools.execute(.archivePreview, target: target)
        XCTAssertTrue(preview.summary.contains("共 1 个文件"), preview.summary)
        XCTAssertTrue(preview.summary.contains("待审 1 个"))
        XCTAssertTrue(preview.summary.contains("部分"))
        XCTAssertFalse(preview.summary.contains("private"))
        XCTAssertNil(preview.file)
        let state = await f.service.snapshot()
        XCTAssertTrue(state.observations.isEmpty)
        XCTAssertTrue(state.cache.isEmpty)
        XCTAssertTrue(state.operations.isEmpty)
        XCTAssertNil(state.audit)
        XCTAssertEqual(keys.reads, 0)
        XCTAssertEqual(reviews, 0)
        try await stale(f.tools, .archiveOrganize, target)
        try await stale(f.tools, .archiveStatus, target)
        try await stale(f.tools, .archivePreview, nil)
    }

    func testChangedProviderConsentOrReplacedFolderInvalidatesSelection() async throws {
        let f = try await fixture()
        let target = try XCTUnwrap(f.tools.targets(for: .archiveOrganize).first)
        guard case .archive(let snapshot, _) = target else { return XCTFail("缺少归档目标") }
        let disclosure = try XCTUnwrap(snapshot.disclosure)
        XCTAssertTrue(disclosure.contains("https://archive.invalid/v1/chat/completions"))
        XCTAssertTrue(disclosure.contains("private-planner"))
        XCTAssertTrue(disclosure.contains(try XCTUnwrap(f.tools.model.archiveProvider).name))
        XCTAssertFalse(target.detail.contains(disclosure))
        XCTAssertTrue(target.detail.contains("关键词"))
        XCTAssertTrue(target.detail.contains("重命名"))
        XCTAssertEqual(keys.reads, 0)
        try f.settings.apply(.init(service: .custom, baseURL: "https://replacement.invalid/v1", model: "private-planner"), apiKeyDraft: "")
        try await stale(f.tools, .archiveOrganize, target)
        XCTAssertTrue(try f.tools.targets(for: .archiveOrganize).isEmpty)
        XCTAssertTrue(try f.tools.targets(for: .archivePreview).isEmpty)
        try f.settings.apply(.init(service: .custom, baseURL: "https://archive.invalid/v1", model: "private-planner"), apiKeyDraft: "")
        let next = try XCTUnwrap(f.tools.targets(for: .archiveOrganize).first)
        f.defaults.set(false, forKey: "archive.autopilot.aiConsent")
        try await stale(f.tools, .archiveOrganize, next)
        f.defaults.set(true, forKey: "archive.autopilot.aiConsent")
        let preview = try XCTUnwrap(f.tools.targets(for: .archivePreview).first)
        try FileManager.default.moveItem(at: workspace, to: root.appending(path: "old"))
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        try await stale(f.tools, .archivePreview, preview)
        try await stale(f.tools, .archiveOrganize, next)
        XCTAssertFalse(f.tools.model.isRunning)
        XCTAssertEqual(reviews, 0)
    }

    func testChangedPermissionsBlockApprovedRequestsEvenAtTheSameLocation() async throws {
        let f = try await fixture()
        let scope = try XCTUnwrap(f.tools.model.workspaceScope)
        let preview = try XCTUnwrap(f.tools.targets(for: .archivePreview).first)
        let organize = try XCTUnwrap(f.tools.targets(for: .archiveOrganize).first)
        let folder = try XCTUnwrap(f.tools.model.workspace)
        try await f.service.setDirectoryPermission(folderID: folder.id, permission: .init())
        try await stale(f.tools, .archivePreview, preview)
        try await stale(f.tools, .archiveOrganize, organize)
        do {
            _ = try await ArchiveWorkspaceScope.$current.withValue(scope) { try await f.service.structureSignature() }
            XCTFail("进行中的整理也应在下一步前复核授权范围")
        } catch is ArchiveError {}
        XCTAssertEqual(keys.reads, 0)
        XCTAssertEqual(reviews, 0)
    }

    func testInsecureArchiveProviderIsUnavailableWithoutTryingAConnection() async throws {
        let f = try await fixture()
        try f.settings.apply(.init(service: .custom, baseURL: "http://archive.invalid/v1", model: "private-planner"), apiKeyDraft: "")
        keys.reads = 0
        XCTAssertTrue(try f.tools.targets(for: .archiveOrganize).isEmpty)
        XCTAssertNotNil(f.tools.unavailableReason(for: .archiveOrganize))
        XCTAssertTrue(try f.tools.targets(for: .archivePreview).isEmpty)
        XCTAssertEqual(keys.reads, 0)
        XCTAssertEqual(reviews, 0)
    }

    func testRunUsesNativeServiceAndReportsOnlySubmissionThenAnonymousCounts() async throws {
        let f = try await fixture()
        let original = workspace.appending(path: "private-file.txt")
        try Data("sample invoice".utf8).write(to: original)
        let selection = try XCTUnwrap(f.tools.targets(for: .archiveOrganize).first)
        let submitted = try await f.tools.execute(.archiveOrganize, target: selection)
        XCTAssertTrue(submitted.submitted)
        XCTAssertTrue(f.tools.model.isRunning)
        XCTAssertTrue(try f.tools.targets(for: .archiveOrganize).isEmpty)
        try await waitForIdle(f.tools.model)
        XCTAssertFalse(f.tools.model.isWatching)
        XCTAssertEqual(reviews, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try Data(contentsOf: workspace.appending(path: "Invoice_2026.txt")), Data("sample invoice".utf8))
        try await stale(f.tools, .archiveOrganize, selection)
        let preview = try await f.tools.execute(.archivePreview, target: f.tools.targets(for: .archivePreview).first)
        XCTAssertTrue(preview.summary.contains("待审 0 个"))
        let status = try await f.tools.execute(.archiveStatus, target: nil)
        XCTAssertTrue(status.summary.contains("共 1 项"))
        for output in [submitted, preview, status] {
            XCTAssertFalse(output.summary.contains("private"))
            XCTAssertFalse(output.summary.contains("archive.invalid"))
            XCTAssertFalse(output.summary.contains("Invoice"))
        }
    }

    func testCancelAndPauseApplyOnlyToTheSelectedRunAndWatcher() async throws {
        let f = try await fixture(watching: true)
        let model = f.tools.model
        defer { if model.isWatching { model.setWatching(false) } }
        let pause = try XCTUnwrap(f.tools.targets(for: .archivePause).first)
        _ = try await f.tools.execute(.archivePause, target: pause)
        XCTAssertFalse(model.isWatching)
        XCTAssertFalse(f.defaults.bool(forKey: "archive.autopilot.watching"))
        try await stale(f.tools, .archivePause, pause)
        model.organize()
        let cancel = try XCTUnwrap(f.tools.targets(for: .archiveCancel).first)
        let output = try await f.tools.execute(.archiveCancel, target: cancel)
        XCTAssertTrue(output.submitted)
        try await waitForIdle(model)
        model.organize()
        try await stale(f.tools, .archiveCancel, cancel)
        model.cancelRun()
        try await waitForIdle(model)
        XCTAssertEqual(reviews, 0)
    }

    func testWatchingDefersChangesAndInvalidatesReviewUntilItCloses() async throws {
        let f = try await fixture(watching: true, removedFolder: true)
        let model = f.tools.model
        defer { model.setWatching(false) }
        let batch = try XCTUnwrap(model.batches.first)
        let request = try XCTUnwrap(model.reviewBatch(batch))
        let reads = keys.reads
        XCTAssertTrue(model.isWatching)
        XCTAssertTrue(try f.tools.targets(for: .archiveOrganize).isEmpty)
        model.organize()
        XCTAssertFalse(model.isRunning)
        XCTAssertTrue(model.canConfirmBatch(request))
        model.folderChanged()
        let invalidated = model.workspaceRevision
        model.folderChanged()
        XCTAssertEqual(model.workspaceRevision, invalidated)
        XCTAssertEqual(keys.reads, reads)
        XCTAssertFalse(model.canConfirmBatch(request))
        XCTAssertFalse(model.isRunning)
        XCTAssertTrue(model.isWatching)
        model.cancelBatchReview(request)
        XCTAssertTrue(model.isRunning)
        let afterStart = keys.reads
        XCTAssertGreaterThan(afterStart, reads)
        try await waitForIdle(model)
        XCTAssertEqual(keys.reads, afterStart)
        XCTAssertFalse(ArchiveFileSystem.exists(workspace.appending(path: "Empty")))
        XCTAssertEqual(model.batches.first?.id, batch.id)
    }

    func testPausingWhileReviewIsOpenDropsDeferredEventsAndRefusesTheConfirmation() async throws {
        let f = try await fixture(watching: true, removedFolder: true)
        let model = f.tools.model
        defer { model.setWatching(false) }
        let request = try XCTUnwrap(model.reviewBatch(try XCTUnwrap(model.batches.first)))
        let reads = keys.reads
        model.folderChanged()
        let pause = try XCTUnwrap(f.tools.targets(for: .archivePause).first)
        _ = try await f.tools.execute(.archivePause, target: pause)
        await model.confirmBatch(request)
        XCTAssertFalse(model.isRunning)
        XCTAssertFalse(model.isReviewingBatch)
        XCTAssertFalse(model.isWatching)
        XCTAssertFalse(f.defaults.bool(forKey: "archive.autopilot.watching"))
        XCTAssertEqual(keys.reads, reads)
        XCTAssertFalse(ArchiveFileSystem.exists(workspace.appending(path: "Empty")))
    }

    func testConfirmedBatchRestoresMonitoringWithoutStartingAnotherPass() async throws {
        let f = try await fixture(watching: true, removedFolder: true)
        let model = f.tools.model
        defer { model.setWatching(false) }
        let batch = try XCTUnwrap(model.batches.first)
        let request = try XCTUnwrap(model.reviewBatch(batch))
        let reads = keys.reads
        let first = Task { await model.confirmBatch(request) }
        let second = Task { await model.confirmBatch(request) }
        await first.value
        await second.value
        XCTAssertTrue(model.isWatching)
        XCTAssertTrue(f.defaults.bool(forKey: "archive.autopilot.watching"))
        XCTAssertEqual(model.activity, .idle)
        XCTAssertFalse(model.isRunning)
        XCTAssertTrue(model.canInspectWorkspace)
        XCTAssertTrue(model.batches.isEmpty)
        XCTAssertTrue(try ArchiveDirectoryFileSystem.isEmpty(workspace.appending(path: "Empty")))
        XCTAssertEqual(keys.reads, reads)
    }

    func testCancelledConfirmationDoesNotConsumeALaterReviewOrStopMonitoring() async throws {
        let f = try await fixture(watching: true, removedFolder: true)
        let model = f.tools.model
        defer { model.setWatching(false) }
        let batch = try XCTUnwrap(model.batches.first)
        let request = try XCTUnwrap(model.reviewBatch(batch))
        let cancelled = Task { await model.confirmBatch(request) }
        cancelled.cancel()
        await cancelled.value
        let next = try XCTUnwrap(model.reviewBatch(batch))
        await model.confirmBatch(request)
        model.cancelBatchReview(request)
        XCTAssertTrue(model.canConfirmBatch(next))
        XCTAssertTrue(model.isWatching)
        XCTAssertFalse(ArchiveFileSystem.exists(workspace.appending(path: "Empty")))
        model.cancelBatchReview(next)
        XCTAssertFalse(model.isRunning)
    }

    func testQueuedWatcherDeliveryCannotCrossAStopAndRestart() async throws {
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var delivered: [String] = []
        // FSEvents can also deliver the absolute path of the newly created workspace.
        // Compare only the two synthetic callbacks across the restart.
        let watcher = ArchiveFolderWatcher(changedPaths: { paths in
            delivered.append(contentsOf: paths.filter { $0 == "old" || $0 == "current" })
        })
        defer { watcher.stop() }
        XCTAssertTrue(watcher.start(url: workspace))
        watcher.enqueue(["old"])
        watcher.stop()
        XCTAssertTrue(watcher.start(url: workspace))
        watcher.enqueue(["current"])
        for _ in 0..<100 where !delivered.contains("current") { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(delivered, ["current"])
    }
}
