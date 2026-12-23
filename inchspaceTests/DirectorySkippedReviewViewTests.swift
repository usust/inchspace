import AppKit
import Carbon.HIToolbox
import XCTest
@testable import inchspace

@MainActor
final class DirectorySkippedReviewViewTests: XCTestCase {
    private typealias Comparison = DirectoryComparison

    private func key(_ path: String) -> Data { Data(path.utf8) }

    private func host(_ a: Comparison.Tree, _ b: Comparison.Tree,
                      onBack: @escaping () -> Void = {}) async throws -> ReviewPanelTestHost {
        let review = try await Comparison.Report.compare(.init(a: a, b: b)).skipped
        return try ReviewPanelTestHost(DirectorySkippedReviewView(review: review, onBack: onBack), width: 640)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func scope(_ index: Int, in panel: ReviewPanelTestHost) throws {
        let control = try XCTUnwrap(panel.control(NSSegmentedControl.self))
        control.selectedSegment = index
        XCTAssertTrue(control.sendAction(control.action, to: control.target))
        panel.view.layoutSubtreeIfNeeded()
    }

    private func attribute(_ key: String, on node: NSObject) -> String? {
        guard node.responds(to: NSSelectorFromString(key)) else { return nil }
        return node.value(forKey: key) as? String
    }

    private func text(_ node: NSObject, depth: Int = 0) -> String {
        let labels = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { attribute($0, on: node) }
        guard depth < 12, node.responds(to: NSSelectorFromString("accessibilityChildren")),
              let children = node.value(forKey: "accessibilityChildren") as? [NSObject] else { return labels.joined() }
        return (labels + children.map { text($0, depth: depth + 1) }).joined(separator: " ")
    }

    private func firstRow(_ panel: ReviewPanelTestHost, count: Int) async throws -> String {
        try await waitUntil {
            panel.view.layoutSubtreeIfNeeded()
            guard let table = panel.control(NSTableView.self) else { return false }
            return table.numberOfRows == count && table.selectedRow == 0 && panel.buttonEnabled("查看详情") == true
        }
        let table = try XCTUnwrap(panel.control(NSTableView.self))
        return text(try XCTUnwrap(table.rowView(atRow: 0, makeIfNecessary: true)))
    }

    // SwiftUI can present Picker(.menu) as a virtual AXPopUpButton with a native tracking menu.
    private var desiredReason = ""
    private var titles: [String] = []

    @objc private func tracking(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu, menu.items.first?.title.hasPrefix("全部原因") == true else { return }
        perform(#selector(choose(_:)), with: menu, afterDelay: 0, inModes: [.eventTracking, .common, .default])
    }

    @objc private func choose(_ menu: NSMenu) {
        titles = menu.items.map(\.title)
        if let index = titles.firstIndex(of: desiredReason) { menu.performActionForItem(at: index) }
        menu.cancelTracking()
    }

    private func reason(_ title: String, in panel: ReviewPanelTestHost) async throws {
        if let control = panel.control(NSPopUpButton.self) {
            titles = control.itemTitles
            control.selectItem(at: try XCTUnwrap(titles.firstIndex(of: title)))
            XCTAssertTrue(control.sendAction(control.action, to: control.target))
        } else {
            let children = try XCTUnwrap(panel.view.accessibilityChildren() as? [NSObject])
            let node = try XCTUnwrap(children.first { attribute("accessibilityRole", on: $0) == "AXPopUpButton" })
            let press = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: press) else { return XCTFail("Cannot press reason picker") }
            titles = []
            desiredReason = title
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(tracking(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
            defer { center.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: nil) }
            _ = node.perform(press)
            try await waitUntil { !titles.isEmpty }
            XCTAssertTrue(titles.contains(title), "\(titles)")
        }
        try await panel.waitFor(title)
    }

    private func escape(_ window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: UInt16(kVK_Escape)))
        XCTAssertTrue(window.performKeyEquivalent(with: event))
    }

    private func sample(onBack: @escaping () -> Void = {}) async throws -> ReviewPanelTestHost {
        let a: Comparison.Tree = [key("both"): .skipped("符号链接"), key("mixed"): .skipped("符号链接"),
                                  key("app"): .skipped("应用或文档包"), key("right"): .directory]
        let b: Comparison.Tree = [key("both"): .skipped("符号链接"), key("mixed"): .skipped("其他挂载卷"),
                                  key("app"): .directory, key("app/hidden"): .skipped("符号链接"), key("right"): .skipped("特殊文件")]
        return try await host(a, b, onBack: onBack)
    }

    func testCountsMaskedSubtreesAndSameReasonOnBothSidesOnce() async throws {
        let panel = try await sample()
        defer { panel.close() }
        let header = try await panel.waitFor("匹配 4 项")
        XCTAssertTrue(header.contains("按原因核对未比较项"), header)
        XCTAssertTrue(header.contains("共 4 条未比较路径 · 仅 A 跳过 1 · 仅 B 跳过 1 · 两侧都跳过 2"), header)
        XCTAssertEqual(panel.view.bounds.size, NSSize(width: 640, height: 469))
        XCTAssertLessThanOrEqual(panel.view.fittingSize.height, 469)
        let picker = try XCTUnwrap(panel.control(NSSegmentedControl.self))
        XCTAssertEqual((0..<picker.segmentCount).compactMap { picker.label(forSegment: $0) }, ["任一侧", "A 侧", "B 侧"])
        let first = try await firstRow(panel, count: 4)
        XCTAssertTrue(first.contains("app，A 未比较 · 应用或文档包，B 目录"), first)

        try await reason("符号链接（2）", in: panel)
        XCTAssertEqual(titles, ["全部原因（4）", "符号链接（2）", "应用或文档包（1）", "特殊文件（1）", "其他挂载卷（1）",
                                "未下载的占位项（0）", "其他原因（0）"])
        try await panel.waitFor("匹配 2 项")
        try scope(2, in: panel)
        try await panel.waitFor("符号链接（1）")
        let shared = try await firstRow(panel, count: 1)
        XCTAssertTrue(shared.contains("both，A 未比较 · 符号链接，B 未比较 · 符号链接"), shared)
        try scope(1, in: panel)
        try await panel.waitFor("符号链接（2）")
        let left = try await firstRow(panel, count: 2)
        XCTAssertEqual(left, shared)
    }

    func testMixedReasonsMustMatchTheSelectedSideAndResetRestoresAllPaths() async throws {
        var returns = 0
        let panel = try await sample { returns += 1 }
        defer { panel.close() }
        try await panel.waitFor("匹配 4 项")
        let first = try await firstRow(panel, count: 4)
        try scope(2, in: panel)
        try await panel.waitFor("匹配 3 项")
        try await reason("其他挂载卷（1）", in: panel)
        let mixed = try await firstRow(panel, count: 1)
        XCTAssertTrue(mixed.contains("mixed，A 未比较 · 符号链接，B 未比较 · 其他挂载卷"), mixed)

        try scope(1, in: panel)
        let empty = try await panel.waitFor("此筛选下没有未比较项")
        XCTAssertTrue(empty.contains("其他挂载卷（0）"), empty)
        XCTAssertEqual(panel.buttonEnabled("查看详情"), false)
        XCTAssertNil(panel.control(NSTableView.self))
        try panel.press("清除筛选")
        try await panel.waitFor("全部原因（4）")
        XCTAssertEqual(panel.control(NSSegmentedControl.self)?.selectedSegment, 0)
        let restored = try await firstRow(panel, count: 4)
        XCTAssertEqual(restored, first)
        try panel.press("返回目录对比")
        XCTAssertEqual(returns, 1)
    }

    func testUnknownReasonAndEscapedPathStaySafeInListAndDetailAndEscapeReturnsOneLevel() async throws {
        let path = key("name\n\u{202e}.txt")
        let a: Comparison.Tree = [path: .skipped("PRIVATE/reason\n"), key("link"): .skipped("符号链接")]
        let b: Comparison.Tree = [path: .file(bytes: 43, seconds: 42, nanoseconds: 7)]
        var returns = 0
        let panel = try await host(a, b) { returns += 1 }
        defer { panel.close() }
        try await panel.waitFor("匹配 2 项")
        try await reason("其他原因（1）", in: panel)
        let label = try await firstRow(panel, count: 1)
        let escaped = "name\\n\\u{202E}.txt"
        XCTAssertTrue(label.contains("\(escaped)，A 未比较 · 其他原因，B 普通文件 · 43 B"), label)
        XCTAssertFalse(label.contains("PRIVATE"))
        try panel.press("查看详情")
        try await waitUntil { panel.window.attachedSheet?.isVisible == true }
        let sheet = try XCTUnwrap(panel.window.attachedSheet)
        let content = try XCTUnwrap(sheet.contentView)
        try await waitUntil { self.text(content).contains("对比详情") }
        let detail = text(content)
        for expected in [escaped, "未比较 · 其他原因", "43 字节", ".000000007 UTC"] {
            XCTAssertTrue(detail.contains(expected), detail)
        }
        XCTAssertFalse(detail.contains("PRIVATE"))
        try escape(sheet)
        try await waitUntil { panel.window.attachedSheet == nil }
        XCTAssertEqual(returns, 0)
        try await panel.waitFor("其他原因（1）")
        let restored = try await firstRow(panel, count: 1)
        XCTAssertEqual(restored, label)
        try escape(panel.window)
        XCTAssertEqual(returns, 1)
    }

    func testPageSelectionResetsForBothSideAndReasonChanges() async throws {
        var a: Comparison.Tree = [:], b: Comparison.Tree = [:]
        for index in 1...202 {
            let id = key(String(format: "item-%03d", index))
            a[id] = .skipped("符号链接")
            if index <= 103 { b[id] = .skipped("特殊文件") }
        }
        let panel = try await host(a, b)
        defer { panel.close() }
        try await panel.waitFor("1/3 页")
        XCTAssertEqual(panel.buttonEnabled("上一页"), false)
        try panel.press("下一页")
        try await panel.waitFor("2/3 页")
        try panel.press("下一页")
        try await panel.waitFor("3/3 页")
        let last = try await firstRow(panel, count: 2)
        XCTAssertTrue(last.contains("item-201"), last)
        XCTAssertEqual(panel.buttonEnabled("下一页"), false)
        try panel.press("上一页")
        try await panel.waitFor("2/3 页")
        let middle = try await firstRow(panel, count: 100)
        XCTAssertTrue(middle.contains("item-101"), middle)

        try scope(2, in: panel)
        try await panel.waitFor("1/2 页")
        let right = try await firstRow(panel, count: 100)
        XCTAssertTrue(right.contains("item-001"), right)
        try panel.press("下一页")
        try await panel.waitFor("2/2 页")
        let rightEnd = try await firstRow(panel, count: 3)
        XCTAssertTrue(rightEnd.contains("item-101"), rightEnd)
        try await reason("特殊文件（103）", in: panel)
        try await panel.waitFor("1/2 页")
        let reset = try await firstRow(panel, count: 100)
        XCTAssertEqual(reset, right)
    }
}
