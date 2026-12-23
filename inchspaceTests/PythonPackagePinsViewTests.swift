import AppKit
import Observation
import XCTest
@testable import inchspace

@MainActor
final class PythonPackagePinsViewTests: XCTestCase {
    @Observable fileprivate final class SnapshotStatus {
        var current = true
    }

    private func host(_ packages: [PythonInstalledPackage], board: NSPasteboard,
                      current: @escaping () -> Bool = { true },
                      beforeCopy: @escaping () -> Void = {}) throws -> ReviewPanelTestHost {
        let snapshot = PythonPackageSnapshot(environmentID: UUID(), packages: packages)
        let view = PythonPackagePinsView(snapshot: snapshot, isCurrent: current, pasteboard: {
            beforeCopy()
            return board
        })
        return try ReviewPanelTestHost(view, width: 540, height: 460)
    }

    /// With one short line the center of the scroll view is empty. Read the
    /// leading text element in the visible document instead.
    private func singleLine(_ panel: ReviewPanelTestHost) throws -> String {
        let document = try XCTUnwrap(panel.control(NSScrollView.self)?.documentView)
        let rect = document.visibleRect.intersection(document.bounds)
        let local = NSPoint(x: rect.minX + AppTokens.rowGap + 8, y: rect.midY)
        let screen = panel.window.convertPoint(toScreen: document.convert(local, to: nil))
        let node = try XCTUnwrap(panel.view.accessibilityHitTest(screen) as? NSObject)
        let text = ["accessibilityLabel", "accessibilityValue"].compactMap { key -> String? in
            guard node.responds(to: NSSelectorFromString(key)) else { return nil }
            return node.value(forKey: key) as? String
        }
        return try XCTUnwrap(text.first)
    }

    func testEmptySnapshotCannotCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let panel = try host([], board: board)
        defer { panel.close() }
        let text = try await panel.waitFor("没有可列出的分发包")
        XCTAssertTrue(text.contains("本次读取成功"), text)
        XCTAssertEqual(panel.buttonEnabled("复制完整清单"), false)
        XCTAssertNotNil(panel.button("返回已安装模块"))
        XCTAssertNil(board.string(forType: .string))
    }

    func testLastPreviewPageCopiesAllPagesInOrderWithTrailingLineFeed() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let packages = (1...201).map { PythonInstalledPackage(name: String(format: "pkg-%03d", $0), version: "1.0") }
        let panel = try host(packages.reversed(), board: board)
        defer { panel.close() }
        let text = try await panel.waitFor("1/3 页")
        XCTAssertTrue(text.contains("201 行"), text)
        XCTAssertTrue(text.contains("共享包和间接依赖"), text)
        XCTAssertEqual(panel.buttonEnabled("上一页"), false)
        try panel.press("下一页")
        try await panel.waitFor("2/3 页")
        try panel.press("下一页")
        let last = try await panel.waitFor("3/3 页")
        XCTAssertEqual(try singleLine(panel), "pkg-201==1.0")
        XCTAssertFalse(last.contains("pkg-101==1.0"), last)
        XCTAssertEqual(panel.buttonEnabled("下一页"), false)
        XCTAssertNil(board.string(forType: .string))
        try panel.press("复制完整清单")
        try await panel.waitFor("已复制完整清单")
        let expected = packages.map { "\($0.name)==1.0\n" }.joined()
        XCTAssertEqual(board.string(forType: .string), expected)
        XCTAssertEqual(panel.view.bounds.size, NSSize(width: 540, height: 460))
        XCTAssertLessThanOrEqual(panel.view.fittingSize.width, 540)
        XCTAssertLessThanOrEqual(panel.view.fittingSize.height, 460)
    }

    func testProblemsPageByOriginalIndexAndNeverShowPartialPinsOrUnsafeValues() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let packages = [PythonInstalledPackage(name: "valid", version: "2.0")] + (1...101).map {
            PythonInstalledPackage(name: "https://fixture.invalid/PRIVATE-\($0)", version: "1")
        }
        let panel = try host(packages, board: board)
        defer { panel.close() }
        let first = try await panel.waitFor("1/2 页")
        XCTAssertTrue(first.contains("101 项需核对"), first)
        XCTAssertTrue(first.contains("未生成部分清单"), first)
        XCTAssertEqual(panel.buttonEnabled("复制完整清单"), false)
        try panel.press("下一页")
        try await panel.waitFor("2/2 页")
        let last = try singleLine(panel)
        XCTAssertTrue(last.contains("第 102 项"), last)
        XCTAssertTrue(last.contains("名称无效"), last)
        for page in [first, last] {
            XCTAssertFalse(page.contains("PRIVATE-"), page)
            XCTAssertFalse(page.contains("valid==2.0"), page)
        }
        XCTAssertEqual(panel.buttonEnabled("复制完整清单"), false)
        XCTAssertNil(board.string(forType: .string))
    }

    func testLongAcceptedNameFitsAndOverlongNameIsRedacted() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let name = String(repeating: "a", count: 252) + "tail"
        for valid in [true, false] {
            let package = PythonInstalledPackage(name: valid ? name : name + "x", version: "1")
            let panel = try host([package], board: board)
            defer { panel.close() }
            try await panel.waitFor(valid ? "1 行" : "1 项需核对")
            let text = try singleLine(panel)
            XCTAssertTrue(text.contains(valid ? "tail==1" : "超过 256 字节"), text)
            XCTAssertEqual(text.contains(name), valid)
            XCTAssertEqual(panel.buttonEnabled("复制完整清单"), valid)
            XCTAssertLessThanOrEqual(panel.view.fittingSize.width, 540)
            XCTAssertLessThanOrEqual(panel.view.fittingSize.height, 460)
            XCTAssertNil(board.string(forType: .string))
        }
    }

    func testSnapshotChangedDuringCopyLeavesExistingClipboardUntouched() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString("PREVIOUS", forType: .string))
        let change = board.changeCount
        let status = SnapshotStatus()
        let panel = try host([.init(name: "package", version: "1")], board: board,
                             current: { status.current }, beforeCopy: { status.current = false })
        defer { panel.close() }
        try await panel.waitFor("1 行")
        XCTAssertEqual(try singleLine(panel), "package==1")
        XCTAssertEqual(panel.buttonEnabled("复制完整清单"), true)
        try panel.press("复制完整清单")
        let text = try await panel.waitFor("模块清单已变化")
        XCTAssertFalse(text.contains("已复制完整清单"), text)
        XCTAssertFalse(text.contains("package==1"), text)
        XCTAssertEqual(panel.buttonEnabled("复制完整清单"), false)
        XCTAssertEqual(board.changeCount, change)
        XCTAssertEqual(board.string(forType: .string), "PREVIOUS")
    }
}
