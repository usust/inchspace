import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class DirectorySizeReviewViewTests: XCTestCase {
    private typealias Comparison = DirectoryComparison

    private func file(_ bytes: Int64, seconds: Int64 = 1) -> Comparison.Item {
        .file(bytes: bytes, seconds: seconds, nanoseconds: 0)
    }

    private func host(_ a: Comparison.Tree, _ b: Comparison.Tree) async throws -> ReviewPanelTestHost {
        let review = try await Comparison.Report.compare(.init(a: a, b: b)).sizes
        return try ReviewPanelTestHost(DirectorySizeReviewView(review: review, onBack: {}), width: AppTokens.sheetWide)
    }

    func testExactLargeBytesAndDefaultDirectionWhenOnlyAIsLarger() async throws {
        let panel = try await host([Data("one".utf8): file(.max), Data("two".utf8): file(.max)], [:])
        defer { panel.close() }
        let text = try await panel.waitFor("净变化 -18446744073709551614 B")
        XCTAssertTrue(text.contains("A 2 个文件，逻辑大小 18446744073709551614 B"), text)
        XCTAssertTrue(text.contains("B 0 个文件，逻辑大小 0 B"), text)
        XCTAssertTrue(text.contains("B 较小（2 项）"), text)
        XCTAssertEqual(panel.control(NSSegmentedControl.self)?.selectedSegment, 1)
        XCTAssertEqual(panel.view.bounds.width, AppTokens.sheetWide, accuracy: 1)
        XCTAssertLessThanOrEqual(panel.view.fittingSize.height, 469)
    }

    func testDistinguishesEmptyDirectoriesFromUncomparedAndDirectoryOnlySnapshots() async throws {
        let fixtures: [(Comparison.Item?, String)] = [
            (nil, "两个目录没有可计入的条目"), (.skipped("符号链接"), "全部条目未比较"),
            (.directory, "可比较项都是目录")
        ]
        for (item, title) in fixtures {
            let tree = item.map { [Data("entry".utf8): $0] } ?? [:]
            let panel = try await host(tree, tree)
            defer { panel.close() }
            let text = try await panel.waitFor(title)
            XCTAssertFalse(text.contains("文件大小相同"), text)
            XCTAssertNil(panel.button("下一页"))
        }
    }

    func testZeroBytesAndTimeOnlyChangesHaveDistinctMessages() async throws {
        let key = Data("file".utf8)
        for (bytes, title) in [(Int64(0), "仅有零字节文件"), (1999, "文件大小相同")] {
            let panel = try await host([key: file(bytes)], [key: file(bytes, seconds: 2)])
            defer { panel.close() }
            let text = try await panel.waitFor(title)
            XCTAssertTrue(text.contains("A 1 个文件，逻辑大小 \(bytes) B"), text)
            XCTAssertTrue(text.contains("B 1 个文件，逻辑大小 \(bytes) B"), text)
            XCTAssertNil(panel.button("查看详情"))
        }
    }

    func testNextPreviousAndDirectionSwitchResetTheVisiblePage() async throws {
        let a = [Data("decrease".utf8): file(10)]
        var b: Comparison.Tree = [:]
        for index in 1...205 { b[Data("increase-\(index)".utf8)] = file(Int64(index)) }
        let panel = try await host(a, b)
        defer { panel.close() }
        let initial = try await panel.waitFor("1/3 页")
        XCTAssertTrue(initial.contains("B 较大（205 项）"), initial)
        let direction = try XCTUnwrap(panel.control(NSSegmentedControl.self))
        XCTAssertEqual(direction.selectedSegment, 0)
        try panel.press("下一页")
        try await panel.waitFor("2/3 页")
        try panel.press("下一页")
        try await panel.waitFor("3/3 页")
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 5)
        try panel.press("上一页")
        try await panel.waitFor("2/3 页")
        direction.selectedSegment = 1
        XCTAssertTrue(direction.sendAction(direction.action, to: direction.target))
        let deadline = ContinuousClock.now + .seconds(2)
        while panel.control(NSTableView.self)?.numberOfRows != 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
            panel.view.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 1)
        XCTAssertNil(panel.button("下一页"))
        direction.selectedSegment = 0
        XCTAssertTrue(direction.sendAction(direction.action, to: direction.target))
        try await panel.waitFor("1/3 页")
    }
}
