import XCTest
@testable import inchspace

@MainActor
final class AIChatWorkspaceToolsTests: XCTestCase {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let counts = AIChatPageCounts()
    private var records = LaunchpadLibrary()
    private var opened: [LaunchItem] = []

    private func fixture() throws -> AIChatWorkspaceTools {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { [root] in try? FileManager.default.removeItem(at: root) }
        return AIChatWorkspaceTools(library: { self.records }, counts: counts, open: { self.opened.append($0) })
    }

    private func stale(_ tools: AIChatWorkspaceTools, _ target: AIChatToolTarget?) async throws {
        do {
            _ = try await tools.execute(.openFavorite, target: target)
            XCTFail("不应打开失效的收藏")
        } catch AIChatToolError.staleTarget {}
    }

    func testCodexAndAppInspectionSummariesReadOnlyCountersFromNativePages() async throws {
        let tools = AIChatWorkspaceTools(library: { XCTFail("不需要启动台"); return .init() }, counts: counts,
                                         open: { _ in XCTFail("不应打开任何应用") })
        let missing = try await tools.execute(.codexSummary, target: nil)
        let unavailable = try await tools.execute(.inspectionSummary, target: nil)
        XCTAssertTrue(missing.summary.contains("尚无"))
        XCTAssertTrue(unavailable.summary.contains("尚无"))
        counts.codex = (12, 5)
        counts.inspections = (3, 1, 2)
        let codex = try await tools.execute(.codexSummary, target: nil)
        let inspection = try await tools.execute(.inspectionSummary, target: nil)
        XCTAssertTrue(codex.summary.contains("已归档 5 个，未归档 7 个"))
        XCTAssertTrue(inspection.summary.contains("检测 3 个应用，其中 1 个有异常，另有 2 个检测失败"))
        XCTAssertNil(inspection.file)
        XCTAssertFalse(codex.submitted)
    }

    func testWebsitePickerExcludesSensitiveLinksAndBindsToTheSavedURL() async throws {
        let tools = try fixture()
        let values = ["example.invalid/docs", "https://user:pass@example.invalid/", "https://example.invalid/?secret=1",
                      "https://example.invalid/#private", "file:///tmp/", "custom://test"]
        records.items = values.map { LaunchItem(name: "private-name", category: .website, target: .website(url: $0)) }
        let summary = try await tools.execute(.launchpadSummary, target: nil)
        XCTAssertTrue(summary.summary.contains("网站 6 项"))
        XCTAssertFalse(summary.summary.contains("private"))
        let options = try await tools.favorites()
        XCTAssertEqual(options.count, 1)
        let target = try XCTUnwrap(options.first)
        XCTAssertTrue(target.detail.contains("https://example.invalid/docs"))
        let output = try await tools.execute(.openFavorite, target: target)
        XCTAssertTrue(output.submitted)
        XCTAssertFalse(output.summary.contains("example.invalid"))
        XCTAssertEqual(opened.first?.target, .website(url: "https://example.invalid/docs"))
        records.items[0].target = .website(url: "https://other.invalid/")
        try await stale(tools, target)
        try await stale(tools, nil)
        XCTAssertEqual(opened.count, 1)
    }

    func testOnlyActualLocalFoldersCanBeOpenedAndReplacingFolderVoidsApproval() async throws {
        let tools = try fixture()
        let directory = root.appending(path: "private-folder", directoryHint: .isDirectory)
        let link = root.appending(path: "link", directoryHint: .isDirectory)
        let file = root.appending(path: "test.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        try Data().write(to: file)
        records.items = [directory, link, file].map { LaunchItem(name: "secret", category: .directory, target: .directory(path: $0.path)) }
        let options = try await tools.favorites()
        XCTAssertEqual(options.count, 1)
        let target = try XCTUnwrap(options.first)
        XCTAssertTrue(target.detail.contains(directory.path))
        let output = try await tools.execute(.openFavorite, target: target)
        XCTAssertFalse(output.summary.contains("private"))
        XCTAssertEqual(opened.count, 1)
        try FileManager.default.moveItem(at: directory, to: root.appending(path: "old"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await stale(tools, target)
        XCTAssertEqual(opened.count, 1)
    }

    func testMovedBookmarkCannotOpenAnUnrelatedDirectoryAtItsOldPath() async throws {
        let tools = try fixture()
        let folder = root.appending(path: "saved", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bookmark = try SecurityScopedBookmarkService.makeBookmark(for: folder)
        records.items = [LaunchItem(name: "folder", category: .directory, target: .directory(path: folder.path), bookmarkData: bookmark)]
        let before = try await tools.favorites()
        let target = try XCTUnwrap(before.first)
        try FileManager.default.moveItem(at: folder, to: root.appending(path: "moved"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let after = try await tools.favorites()
        XCTAssertTrue(after.isEmpty)
        try await stale(tools, target)
        XCTAssertTrue(opened.isEmpty)
    }

    func testLanguageReadFiltersUnknownMetadataAndNeverOpensApplication() async throws {
        let tools = try fixture()
        let bundle = root.appending(path: "Private.app", directoryHint: .isDirectory)
        let contents = bundle.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "Resources/Base.lproj"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": "example.private.synthetic",
            "CFBundleName": "Private", "CFBundleLocalizations": ["en", "zh-Hans", "zh-Hant", "Base", "private-text"],
            "CFBundleDevelopmentRegion": "en"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        XCTAssertThrowsError(try AIChatAppSelection(url: contents))
        let selection = try AIChatAppSelection(url: bundle)
        let summary = try await selection.languages(service: AppLanguageService()).summary
        XCTAssertTrue(summary.contains("简体中文"), summary)
        XCTAssertTrue(summary.contains("繁体中文"), summary)
        XCTAssertFalse(summary.lowercased().contains("private"))
        XCTAssertTrue(opened.isEmpty)
        records.items = [LaunchItem(name: "Private", category: .application,
                                    target: .application(bundleIdentifier: "example.private.synthetic", path: bundle.path))]
        let options = try await tools.favorites()
        let target = try XCTUnwrap(options.first)
        try await stale(tools, .app(selection))
        let result = try await tools.execute(.openFavorite, target: target)
        XCTAssertTrue(result.submitted)
        XCTAssertEqual(opened.first?.target, .application(bundleIdentifier: "", path: bundle.path))
        records.items[0].target = .application(bundleIdentifier: "example.other.app", path: bundle.path)
        let wrongApp = try await tools.favorites()
        XCTAssertTrue(wrongApp.isEmpty)
        try FileManager.default.removeItem(at: bundle)
        try await stale(tools, target)
        do {
            _ = try await selection.languages(service: AppLanguageService())
            XCTFail("不可读取未获批准的目标")
        } catch AIChatToolError.staleTarget {}
        XCTAssertEqual(opened.count, 1)
    }

    func testUnreadableOrAmbiguousFavoritesDoNotReturnStaleChoices() async throws {
        let tools = try fixture()
        let item = LaunchItem(name: "demo", category: .website, target: .website(url: "https://example.invalid/"))
        records.items = [item, item]
        do {
            _ = try await tools.favorites()
            XCTFail("不能使用重复的收藏 ID")
        } catch AIChatToolError.unavailable {}
        let failing = AIChatWorkspaceTools(library: { throw CocoaError(.fileReadUnknown) }, counts: counts)
        do {
            _ = try await failing.execute(.launchpadSummary, target: nil)
            XCTFail("不能将载入失败报告为空收藏")
        } catch AIChatToolError.unavailable {}
        XCTAssertTrue(opened.isEmpty)
    }
}
