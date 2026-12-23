import Darwin
import XCTest
@testable import inchspace

final class FileSyncHistorySearchTests: XCTestCase {
    private func version(_ name: String, _ date: Date, paths: [(String, Bool)], complete: Bool = true,
                         taskID: UUID = UUID()) -> FileSyncVersion {
        var info = stat()
        info.st_size = 7
        let identity = FileSyncVersion.Identity(info)
        let entries = paths.map { path, deleted in
            FileSyncVersion.Entry(id: UUID(), path: path, original: identity, saved: identity, deleted: deleted)
        }
        return FileSyncVersion(id: UUID(), taskID: taskID, name: name, date: date,
                               originalDirectory: "/tmp/\(name)", complete: complete, entries: entries)
    }

    private func search(_ versions: [FileSyncVersion], _ term: String, page: Int = 0) async throws -> FileSyncHistorySearch {
        try await FileSyncHistorySearch.search(versions, request: .init(revision: UUID(), term: term, page: page))
    }

    func testMatchesLoadedRelativePathsInDateOrderAndKeepsVersionEntryIdentity() async throws {
        let older = version("同名任务", Date(timeIntervalSince1970: 10), paths: [("src/图.txt", false)])
        var newer = version("同名任务", Date(timeIntervalSince1970: 20), paths: [("docs/readme.md", false)])
        var shared = try XCTUnwrap(older.entries.first)
        shared.deleted = true
        newer.entries.append(shared)
        let result = try await search([older, newer], " 图 ")
        let hits = result.hits
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.versionCount, 2)
        XCTAssertEqual(hits.map(\.id.version), [newer.id, older.id])
        XCTAssertEqual(hits.map(\.id.entry), [shared.id, shared.id])
        XCTAssertEqual(Set(hits.map(\.id)).count, 2)
        XCTAssertEqual(hits.map(\.path), ["src/图.txt", "src/图.txt"])
        XCTAssertEqual(hits.map(\.status), ["已删除", "已更改"])
        XCTAssertEqual(hits.map(\.versionLabel), [newer.versionLabel, older.versionLabel])
        XCTAssertEqual(hits.first?.resolve(in: [older, newer])?.taskID, newer.taskID)
        XCTAssertNil(hits.first?.resolve(in: [older]))
    }

    func testInterruptedStatusAndCaseInsensitiveSearchOnlyUseLoadedRelativePaths() async throws {
        let interrupted = version("中断", .now, paths: [("src/NAME.txt", false), ("src/name.old", true)], complete: false)
        let result = try await search([interrupted], "Src/name")
        let hit = try XCTUnwrap(result.hits.first)
        XCTAssertEqual(result.versionCount, 1)
        XCTAssertEqual(result.hits.map(\.status), ["中断前副本", "中断前副本 · 已删除"])
        XCTAssertEqual(hit.originalDirectory, "/tmp/中断")
        XCTAssertEqual(hit.bytes, 7)
        for term in ["内容正文", "/tmp", "中断", " \n\t"] {
            let empty = try await search([interrupted], term)
            XCTAssertEqual(empty.count, 0)
            XCTAssertEqual(empty.pages, 0)
            XCTAssertTrue(empty.hits.isEmpty)
        }
    }

    func testPagesCountAllMatchesAndOnlyKeepTheRequestedSlice() async throws {
        let limit = FileSyncHistorySearch.pageSize
        XCTAssertEqual(limit, 50)
        let newer = version("一", Date(timeIntervalSince1970: 20), paths: (0..<limit).map { ("src/\($0)", false) })
        let older = version("二", Date(timeIntervalSince1970: 10), paths: [("ignore", false), ("src/old", false)])
        let exact = try await search([newer], "src")
        XCTAssertEqual(exact.pages, 1)
        XCTAssertEqual(exact.hits.count, limit)
        let first = try await search([older, newer], "src")
        XCTAssertEqual(first.hits.map(\.id), exact.hits.map(\.id))
        let second = try await search([older, newer], "src", page: 1)
        for page in [first, second] {
            XCTAssertEqual(page.pages, 2)
            XCTAssertEqual(page.versionCount, 2)
            XCTAssertEqual(page.count, limit + 1)
        }
        XCTAssertEqual(second.hits.map(\.path), ["src/old"])
        XCTAssertEqual(second.hits.first?.resolve(in: [newer, older]), older)
        XCTAssertNotEqual(second.request, first.request)
        let refreshed = FileSyncHistorySearch.Request(revision: UUID(), term: "src", page: 1)
        XCTAssertNotEqual(second.request, refreshed)
    }

    func testLocatingRejectsRemovedEntriesAndChangedUTF8EvenForEquivalentText() async throws {
        var original = version("一", .now, paths: [("é.txt", false)])
        let result = try await search([original], "txt")
        let hit = try XCTUnwrap(result.hits.first)
        let old = try XCTUnwrap(original.entries.first)
        original.entries = []
        XCTAssertNil(hit.resolve(in: [original]))
        let equivalent = "e\u{301}.txt"
        XCTAssertEqual(old.path, equivalent)
        original.entries = [.init(id: old.id, path: equivalent, original: old.original, saved: old.saved)]
        XCTAssertNil(hit.resolve(in: [original]))
    }

    func testCancellationDoesNotPublishEvenAnEmptyPartialResult() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await FileSyncHistorySearch.search([], request: .init(revision: UUID(), term: "x", page: 0))
        }
        do {
            _ = try await task.value
            XCTFail("已取消的搜索不应返回结果")
        } catch is CancellationError {}
    }

    func testSearchScopeHasExplicitCurrentAndAllValues() {
        XCTAssertEqual(FileSyncHistorySearchScope.allCases, [.version, .all])
        XCTAssertEqual(FileSyncHistorySearchScope.version.rawValue, "此版本")
        XCTAssertEqual(FileSyncHistorySearchScope.all.rawValue, "所有版本")
    }
}
