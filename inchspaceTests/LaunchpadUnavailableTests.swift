import XCTest
@testable import inchspace

@MainActor
final class LaunchpadUnavailableTests: XCTestCase {
    private func makeRepository(_ library: LaunchpadLibrary) throws -> (LaunchpadRepository, LaunchpadPersistenceService) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let persistence = LaunchpadPersistenceService(fileURL: folder.appending(path: "launchpad.json"))
        try persistence.save(library)
        return (LaunchpadRepository(persistence: persistence), persistence)
    }

    func testAcrossCategoriesKeepsPageGroupAndMemberOrderWithoutProbingOrChangingTheLibrary() throws {
        func app(_ name: String, _ page: Int = 0, _ available: Bool = false) -> LaunchItem {
            LaunchItem(name: name, category: .application, target: .application(bundleIdentifier: "fixture.\(name)", path: nil),
                       pageIndex: page, isAvailable: available)
        }
        let a = app("一"), b = app("二"), later = app("三", 1), first = app("四"), available = app("五", 0, true)
        let group = LaunchGroup(name: "常用", category: .application, orderIndex: 1, itemIDs: [b.id, available.id, a.id])
        let folder = LaunchItem(name: "工程", category: .directory, target: .directory(path: "/fixture/工程"), isAvailable: false)
        let website = LaunchItem(name: "文档", category: .website, target: .website(url: "https://example.test"), isAvailable: false)
        let (repository, persistence) = try makeRepository(.init(items: [website, later, a, folder, first, available, b],
                                                                groups: [group], selectedPages: [.application: 1]))
        let before = repository.library
        let bytes = try Data(contentsOf: persistence.fileURL)
        let rows = LaunchpadUnavailableRow.rows(in: repository)
        XCTAssertEqual(rows.map(\.id), [first.id, b.id, a.id, later.id, folder.id, website.id])
        XCTAssertEqual(rows.map(\.subtitle), ["应用收藏", "应用收藏 · 常用", "应用收藏 · 常用", "应用收藏", "目录", "网站"])
        XCTAssertTrue(rows.dropLast().allSatisfy { $0.actionTitle == "重新定位…" })
        XCTAssertEqual(rows.last?.actionTitle, "编辑网站…")
        XCTAssertEqual(repository.library, before)
        XCTAssertEqual(try Data(contentsOf: persistence.fileURL), bytes)
    }

    func testSameNamesUseOnlySearchContextAndNeverExposeFullTargets() throws {
        let folders = ["开发", "归档"].enumerated().map { index, parent in
            LaunchItem(name: "资料", category: .directory, target: .directory(path: "/Users/private-user/\(parent)/子目录/资料"),
                       orderIndex: index, isAvailable: false)
        }
        let sites = (1...2).map { index in
            LaunchItem(name: "发布", category: .website, target: .website(url: "https://example.test/private/\(index)?token=hidden#tag"),
                       iconReference: "https://private.test/icon", orderIndex: index, isAvailable: false)
        }
        let (repository, _) = try makeRepository(.init(items: folders + sites))
        let rows = LaunchpadUnavailableRow.rows(in: repository)
        XCTAssertEqual(rows.map(\.subtitle), ["目录 · 开发/子目录", "目录 · 归档/子目录", "网站 · example.test · 同名 1/2", "网站 · example.test · 同名 2/2"])
        XCTAssertEqual(rows.map(\.id), (folders + sites).map(\.id))
        for item in folders + sites { repository.markAvailable(itemID: item.id) }
        XCTAssertTrue(LaunchpadUnavailableRow.rows(in: repository).isEmpty)
        repository.markUnavailable(itemID: sites[1].id)
        XCTAssertEqual(LaunchpadUnavailableRow.rows(in: repository).map(\.id), [sites[1].id])
    }

    func testFreshImportsRequiringLocalAuthorizationAreIncludedWithoutAnOpenAttempt() throws {
        let app = LaunchItem(name: "应用", category: .application, target: .application(bundleIdentifier: "test.app", path: nil))
        let folder = LaunchItem(name: "项目", category: .directory, target: .directory(path: "/fixture/folder"))
        let site = LaunchItem(name: "网页", category: .website, target: .website(url: "https://example.test"))
        let incoming = LaunchpadLibrary(items: [folder, site, app])
        let result = ConfigurationImportCoordinator.preparedLibrary(incoming, local: .init())
        let (repository, _) = try makeRepository(result)
        XCTAssertEqual(LaunchpadUnavailableRow.rows(in: repository).map(\.id), [app.id, folder.id])
    }

    func testDisplayOrderDoesNotChangeDuplicateNumbersFromSearch() throws {
        func site(_ index: Int, order: Int) -> LaunchItem {
            LaunchItem(name: "发布", category: .website, target: .website(url: "https://example.test/\(index)"),
                       orderIndex: order, isAvailable: false)
        }
        let first = site(1, order: 1), second = site(2, order: 0)
        let (repository, _) = try makeRepository(.init(items: [first, second]))
        let rows = LaunchpadUnavailableRow.rows(in: repository)
        XCTAssertEqual(rows.map(\.id), [second.id, first.id])
        let matches = repository.library.searchEntries(matching: ["发布"])
        for row in rows {
            let entry = try XCTUnwrap(matches.first { $0.id == .shortcut(row.id, .website) })
            XCTAssertEqual(entry.subtitle, row.subtitle.replacingOccurrences(of: " · 同名", with: " · 目标不可用 · 同名"))
        }
    }

    func testStaleRowsAndStalePanelCallbacksCannotRebindChangedRemovedOrRecoveredItems() throws {
        let item = LaunchItem(name: "文件夹", category: .directory, target: .directory(path: "/fixture/old"), isAvailable: false)
        let (repository, persistence) = try makeRepository(.init(items: [item]))
        let row = try XCTUnwrap(LaunchpadUnavailableRow.rows(in: repository).first)
        XCTAssertTrue(row.isCurrent(in: repository))
        let missing = persistence.fileURL.appending(path: "not-a-directory")
        func reject() throws {
            let snapshot = repository.library
            XCTAssertFalse(row.isCurrent(in: repository))
            XCTAssertFalse(try LaunchpadRelocation.apply(missing, to: item, in: repository))
            XCTAssertEqual(repository.library, snapshot)
        }
        repository.markAvailable(itemID: item.id)
        try reject()
        repository.markUnavailable(itemID: item.id)
        try repository.updateItem(id: item.id, bookmarkData: Data([1]))
        try reject()
        try repository.replaceConfiguration(.init(items: [item]))
        try repository.updateItem(id: item.id, target: .directory(path: "/fixture/other"))
        try reject()
        repository.deleteItem(item.id, capacity: 24)
        try reject()
    }

    func testRelocationPreservesReferencesAndRejectsAnExistingTarget() throws {
        let original = LaunchItem(name: "原名称", category: .directory, target: .directory(path: "/fixture/old"), isAvailable: false)
        let (repository, persistence) = try makeRepository(.init(items: [original]))
        let root = persistence.fileURL.deletingLastPathComponent()
        let selection = root.appending(path: "new", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: selection, withIntermediateDirectories: true)
        let existing = LaunchItem(name: "其他", category: .directory, target: .directory(path: root.path))
        try repository.add(existing, capacity: 24)
        let before = repository.library
        XCTAssertThrowsError(try LaunchpadRelocation.apply(root, to: original, in: repository)) { error in
            guard case LaunchpadRepository.RepositoryError.duplicateItem = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(repository.library, before)
        XCTAssertTrue(try LaunchpadRelocation.apply(selection, to: original, in: repository))
        let edited = try XCTUnwrap(repository.item(withID: original.id))
        XCTAssertEqual(edited.name, original.name)
        XCTAssertEqual(edited.target, .directory(path: selection.path))
        XCTAssertNotNil(edited.bookmarkData)
        XCTAssertTrue(edited.isAvailable)
        XCTAssertEqual(repository.library.items.map(\.id), before.items.map(\.id))
        XCTAssertEqual(repository.library.selectedPages, before.selectedPages)
        XCTAssertTrue(LaunchpadUnavailableRow.rows(in: repository).isEmpty)
        repository.saveImmediately()
        XCTAssertEqual(try persistence.load(), repository.library)
    }

    func testSavingWebsiteKeepsItListedUntilTheNextSuccessfulOpen() async throws {
        let website = LaunchItem(name: "指南", category: .website, target: .website(url: "https://old.test"), isAvailable: false)
        let (repository, _) = try makeRepository(.init(items: [website]))
        let row = try XCTUnwrap(LaunchpadUnavailableRow.rows(in: repository).first)
        XCTAssertFalse(LaunchpadRelocation.canReplace(website, in: repository))
        try await repository.saveWebsite(replacing: website, name: "用户指南", address: "new.test", iconAddress: "new.test/icon") { _ in
            XCTFail("A fully supplied edit needs no network request")
            return nil
        }
        XCTAssertFalse(row.isCurrent(in: repository))
        let remaining = LaunchpadUnavailableRow.rows(in: repository)
        XCTAssertEqual(remaining.map(\.id), [website.id])
        XCTAssertEqual(remaining.first?.item.name, "用户指南")
        repository.markOpened(itemID: website.id)
        XCTAssertTrue(LaunchpadUnavailableRow.rows(in: repository).isEmpty)
    }

    func testWebsiteRepairDoesNotUseVerificationOfAnOlderURLDuringLookup() async throws {
        let site = LaunchItem(name: "指南", category: .website, target: .website(url: "https://old.test"), isAvailable: false)
        let (repository, _) = try makeRepository(.init(items: [site]))
        do {
            try await repository.saveWebsite(replacing: site, name: "指南", address: "new.test", iconAddress: "") { _ in
                repository.markOpened(itemID: site.id)
                return nil
            }
            XCTFail("The old destination recovered while the editor was still open")
        } catch LaunchpadRepository.RepositoryError.websiteChanged { }
        let current = try XCTUnwrap(repository.item(withID: site.id))
        XCTAssertEqual(current.target, site.target)
        XCTAssertTrue(current.isAvailable)
    }
}
