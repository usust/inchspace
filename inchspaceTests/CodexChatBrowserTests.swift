import XCTest
@testable import inchspace

@MainActor
final class CodexChatBrowserTests: XCTestCase {
    typealias Browser = CodexChatBrowser
    typealias Directory = CodexChatDirectory
    private enum FixtureError: Error { case expected }

    private func chat(_ path: String, title: String = "同名对话", updated: TimeInterval = 10,
                      archived: Bool = false, id: UUID = UUID()) -> CodexChat {
        CodexChat(id: id, name: title, preview: "", cwd: path, updatedAt: updated, isArchived: archived)
    }

    private func load(_ chats: [CodexChat], delete: @escaping @MainActor (UUID) async throws -> Void = { _ in XCTFail("Unexpected deletion") }) async -> Browser {
        let browser = Browser()
        await browser.refresh { .init(chats: chats, delete: delete) }
        return browser
    }

    private func request(_ browser: Browser, selection: Bool = false) -> Browser.Request {
        .init(revision: browser.revision, ids: selection ? browser.selection : Set(browser.visible.map(\.id)), rows: browser.visible, requiresSelection: selection)
    }

    private func finish(_ browser: Browser) async {
        for _ in 0..<200 where browser.processing { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(browser.processing)
    }

    func testDirectoryGroupingPreservesRawBytesAndOrdersByLatestThenPath() {
        let paths = ["/A/repo", "/a/repo", "/A/repo/child", "/A/repo-old", "/B/repo", "", " ", "/A/é", "/A/e\u{301}", "/A/repo/"]
        let chats = paths.map { chat($0) } + [chat(paths[0], updated: 20, archived: true)]
        let groups = Directory.summaries(chats)
        XCTAssertEqual(groups.count, paths.count)
        XCTAssertEqual(groups.first?.id, Directory(paths[0]))
        XCTAssertEqual(groups.first?.current, 1)
        XCTAssertEqual(groups.first?.archived, 1)
        XCTAssertEqual(groups.first?.updatedAt, 20)
        XCTAssertEqual(groups.dropFirst().map(\.id.bytes), paths.dropFirst().map { Data($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) })
        XCTAssertEqual(groups.map(\.id), Directory.summaries(chats.reversed()).map(\.id))
        XCTAssertEqual(Directory("").label, "未记录目录")
        XCTAssertNotEqual(Directory("").label, Directory(" ").label)
        XCTAssertNotEqual(Directory("/A/é").label, Directory("/A/e\u{301}").label)
        for path in paths {
            let result = Browser.Filter(directory: Directory(path)).apply(to: chats)
            XCTAssertEqual(result.map(\.id), chats.filter { $0.cwd.utf8.elementsEqual(path.utf8) }.map(\.id))
        }
        XCTAssertEqual(Browser.Filter().apply(to: chats).count, chats.count)
    }

    func testDirectoryIntersectsArchiveAndTextAndDisappearingDirectoryStaysEmpty() async {
        let target = chat("/A/repo", title: "发布", archived: true)
        let other = chat("/B/repo", title: "发布", archived: true)
        let browser = await load([target, other, chat("/A/repo", title: "发布"), chat("/A/repo", title: "其他", archived: true)])
        browser.updateFilter { $0.scope = .archived; $0.query = " 发布 " }
        browser.selection = [other.id]
        browser.updateFilter { $0.directory = Directory(target.cwd) }
        XCTAssertEqual(browser.visible.map(\.id), [target.id])
        XCTAssertTrue(browser.selection.isEmpty)
        await browser.refresh { .init(chats: [other], delete: { _ in XCTFail("Unexpected deletion") }) }
        XCTAssertTrue(browser.visible.isEmpty)
        XCTAssertEqual(browser.filter.directory, Directory(target.cwd))
        browser.updateFilter { $0.directory = nil }
        XCTAssertEqual(browser.visible.map(\.id), [other.id])
        XCTAssertEqual(browser.filter.query, " 发布 ")
        XCTAssertEqual(browser.filter.scope, .archived)
    }

    func testStaleInspectorAndContextActionsFailClosed() async {
        let a = chat("/a"), b = chat("/b")
        let browser = await load([a, b])
        browser.selection = [a.id]
        let inspector = request(browser, selection: true)
        XCTAssertEqual(browser.copiedIDs(inspector), a.id.uuidString.lowercased())
        browser.selection = [b.id]
        XCTAssertFalse(browser.matches(inspector))
        XCTAssertTrue(browser.copiedIDs(inspector).isEmpty)
        browser.requestDeletion(inspector)
        XCTAssertNil(browser.pending)
        let context = Browser.Request(revision: browser.revision, ids: [a.id], rows: browser.visible)
        XCTAssertTrue(browser.matches(context))
        browser.updateFilter { $0.directory = Directory("/b") }
        XCTAssertFalse(browser.matches(context))
        XCTAssertTrue(browser.copiedIDs(context).isEmpty)
        let partial = Browser.Request(revision: browser.revision, ids: [a.id, b.id], rows: browser.visible)
        XCTAssertFalse(browser.matches(partial))
        browser.requestDeletion(partial)
        XCTAssertNil(browser.pending)
    }

    func testRevealingOnlyVisibleDirectoriesPreservesRefreshFailure() async {
        let a = chat("/a"), b = chat("/b")
        let browser = await load([a, b, chat("/a"), chat("")])
        let all = request(browser)
        var shown: [String] = []
        browser.reveal(all, exists: { !$0.isEmpty }, show: { shown = $0 })
        XCTAssertEqual(shown, ["/a", "/b"])
        XCTAssertTrue(browser.errorMessage?.contains("1 个工作目录") == true)
        browser.updateFilter { $0.directory = Directory("/b") }
        browser.reveal(all, exists: { _ in XCTFail("Stale request"); return true }, show: { _ in XCTFail("Stale request") })
        await browser.refresh { throw FixtureError.expected }
        let error = browser.errorMessage
        XCTAssertFalse(browser.ready)
        XCTAssertNotNil(error)
        let offline = request(browser)
        browser.reveal(offline, exists: { _ in XCTFail("Offline"); return true }, show: { _ in XCTFail("Offline") })
        XCTAssertEqual(browser.errorMessage, error)
        XCTAssertEqual(browser.copiedIDs(offline), b.id.uuidString.lowercased())
        browser.requestDeletion(offline)
        XCTAssertNil(browser.pending)
    }

    func testConfirmationCannotShrinkExpandOrFollowSameIDThroughRefresh() async throws {
        let a = chat("/a"), b = chat("/b"), c = chat("/c")
        let browser = await load([a, b, c])
        for replacement in [Set([a.id]), Set([a.id, b.id, c.id])] {
            browser.selection = [a.id, b.id]
            browser.requestDeletion(request(browser, selection: true))
            let original = try XCTUnwrap(browser.pending)
            browser.selection = replacement
            browser.confirmDeletion(original)
            XCTAssertNil(browser.pending)
            XCTAssertFalse(browser.deleting)
        }
        browser.requestDeletion(request(browser))
        let old = try XCTUnwrap(browser.pending)
        await browser.refresh { .init(chats: [a, b, chat("/new", id: c.id)], delete: { _ in XCTFail("Unexpected deletion") }) }
        XCTAssertNil(browser.pending)
        XCTAssertFalse(browser.matches(old))
        browser.requestDeletion(request(browser))
        let newer = try XCTUnwrap(browser.pending)
        browser.confirmDeletion(old)
        XCTAssertEqual(browser.pending?.id, newer.id)
        browser.updateFilter { $0.scope = .current }
        XCTAssertNil(browser.pending)
        browser.confirmDeletion(newer)
        XCTAssertFalse(browser.deleting)
    }

    func testRetryReconfirmsOnlyFailuresAndNeverIncludesUnexecutedItems() async throws {
        let a = chat("/a"), b = chat("/a"), c = chat("/a")
        let browser = Browser()
        var calls = [UUID]()
        await browser.refresh {
            .init(chats: [a, b, c]) { [weak browser] id in
                calls.append(id)
                if id == b.id && calls.count == 2 {
                    browser?.batch.cancel()
                    throw FixtureError.expected
                }
            }
        }
        let all = request(browser)
        browser.requestDeletion(all)
        browser.confirmDeletion(try XCTUnwrap(browser.pending))
        browser.updateFilter { $0.directory = Directory("/hidden") }
        XCTAssertNil(browser.filter.directory)
        await finish(browser)
        XCTAssertEqual(calls, [a.id, b.id])
        XCTAssertEqual(browser.chats.map(\.id), [b.id, c.id])
        XCTAssertEqual(browser.lastDeletedCount, 1)
        browser.batch.retry()
        let retry = try XCTUnwrap(browser.pending)
        XCTAssertEqual(retry.ids, [b.id])
        XCTAssertEqual(calls, [a.id, b.id])
        browser.cancelDeletion(retry)
        browser.confirmDeletion(retry)
        XCTAssertFalse(browser.deleting)
        browser.batch.retry()
        let secondRetry = try XCTUnwrap(browser.pending)
        XCTAssertNotEqual(retry.id, secondRetry.id)
        browser.cancelDeletion(retry)
        browser.confirmDeletion(retry)
        XCTAssertEqual(browser.pending?.id, secondRetry.id)
        browser.confirmDeletion(secondRetry)
        await finish(browser)
        XCTAssertEqual(calls, [a.id, b.id, b.id])
        XCTAssertEqual(browser.chats.map(\.id), [c.id])
        XCTAssertFalse(browser.batch.canRetry)
    }

    func testHiddenRetryExpiresOnAnyFilterChangeOrRefreshEvenIfTheIDIsStillVisible() async throws {
        for mode in 0...3 {
            let a = chat("/a"), b = chat("/b")
            var calls = [UUID]()
            let browser = await load([a, b]) { id in calls.append(id); throw FixtureError.expected }
            let original = Browser.Request(revision: browser.revision, ids: [a.id], rows: browser.visible)
            browser.requestDeletion(original)
            browser.confirmDeletion(try XCTUnwrap(browser.pending))
            await finish(browser)
            XCTAssertTrue(browser.batch.canRetry)
            switch mode {
            case 0: browser.updateFilter { $0.directory = Directory("/b") }
            case 1: browser.updateFilter { $0.scope = .current }
            case 2: browser.updateFilter { $0.query = "同名" }
            default: await browser.refresh { throw FixtureError.expected }
            }
            browser.batch.retry()
            XCTAssertFalse(browser.batch.canRetry)
            XCTAssertNil(browser.pending)
            XCTAssertEqual(calls, [a.id])
        }
    }
}
