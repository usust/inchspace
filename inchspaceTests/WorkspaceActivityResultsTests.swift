import XCTest
@testable import inchspace

@MainActor
final class WorkspaceActivityResultsTests: XCTestCase {
    func testSourceCountsUseDistinctTargetsEvenWhenUUIDAndPageMatch() {
        let id = UUID()
        let cases: [(WorkspaceActivityResults.Source, WorkspaceEntry.Target)] = [
            (.approval, .approval(id)), (.sync, .sync(id)), (.task, .task(id)),
            (.transfer, .transfer(id)), (.document, .document(id))
        ]
        let items = cases.map { WorkspaceEntry(id: $0.1, title: "发布", subtitle: $0.0.rawValue) }
        let distinct = WorkspaceActivity.distinct(items + items.reversed())
        XCTAssertEqual(WorkspaceActivityResults(distinctItems: distinct, source: .all).rows, items)
        for (source, target) in cases {
            let filtered = WorkspaceActivityResults(distinctItems: distinct, source: source)
            XCTAssertEqual(filtered.rows.map(\.id), [target])
            XCTAssertEqual(filtered.count(.all), items.count)
            for (other, _) in cases { XCTAssertEqual(filtered.count(other), 1) }
        }
    }

    func testSameNameRowsPreserveOriginalOrderAndUseOnlySafeSummaries() {
        let first = WorkspaceEntry(id: .task(UUID()), title: "发布", subtitle: "运行失败 · 查看日志")
        let other = WorkspaceEntry(id: .sync(UUID()), title: "发布", subtitle: "同步失败 · 查看原因")
        let second = WorkspaceEntry(id: .task(UUID()), title: "发布", subtitle: first.subtitle)
        let items = [first, other, second]
        let results = WorkspaceActivityResults(distinctItems: items, source: .task)
        XCTAssertEqual(results.rows.map(\.id), [first.id, second.id])
        XCTAssertEqual(results.rows.map(\.subtitle), ["运行失败 · 查看日志 · 同名 1/2", "运行失败 · 查看日志 · 同名 2/2"])
        XCTAssertEqual(results.count(.task), 2)
        XCTAssertEqual(results.count(.sync), 1)
        XCTAssertEqual(WorkspaceActivityResults(distinctItems: items, source: .sync).rows, [other])
        XCTAssertEqual(WorkspaceActivityResults(distinctItems: items, source: .all).rows.map(\.id), items.map(\.id))
    }

    func testResolvedSourceStaysEmptyAsOtherSourcesChangeAndShowsNewItems() {
        let transfer = WorkspaceEntry(id: .transfer(UUID()), title: "发布.md", subtitle: "传输待重连")
        let document = WorkspaceEntry(id: .document(UUID()), title: "发布.md", subtitle: "远程编辑 · 等待回传")
        let resolved = WorkspaceActivityResults(distinctItems: [transfer], source: .document)
        XCTAssertTrue(resolved.rows.isEmpty)
        XCTAssertEqual(resolved.count(.all), 1)
        XCTAssertEqual(resolved.count(.document), 0)
        XCTAssertEqual(resolved.count(.transfer), 1)
        XCTAssertEqual(WorkspaceActivityResults(distinctItems: [transfer, document], source: .document).rows, [document])
        let empty = WorkspaceActivityResults(distinctItems: [], source: .all)
        XCTAssertTrue(empty.rows.isEmpty)
        for source in WorkspaceActivityResults.Source.allCases { XCTAssertEqual(empty.count(source), 0) }
    }
}
