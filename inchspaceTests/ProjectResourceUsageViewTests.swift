import AppKit
import XCTest
@testable import inchspace

@MainActor
final class ProjectResourceUsageViewTests: XCTestCase {
    private typealias Usage = ProjectResourceUsage

    private func ref(_ kind: ProjectReference.Kind = .task) -> ProjectReference {
        .init(kind: kind, objectID: UUID())
    }

    private func host(_ projects: [WorkspaceProject], labels: [Usage.Label],
                      onClose: @escaping () -> Void = {}) async throws -> ReviewPanelTestHost {
        let report = try await Usage.build(.init(projects: projects, labels: labels, unknown: [.server]))
        return try ReviewPanelTestHost(ProjectResourceUsageView(report: report, onClose: onClose), width: 540, height: 460)
    }

    private func library(onClose: @escaping () -> Void = {}) async throws -> ReviewPanelTestHost {
        let missing = ref(), build = ref(), folder = ref(.shortcut), python = ref(.python), duplicate = ref(), server = ref(.server)
        let a = WorkspaceProject(name: "项目甲", resources: [missing, build, folder, python, duplicate, server],
                                 startup: [missing, build, folder])
        let b = WorkspaceProject(name: "项目乙", resources: [build, server])
        return try await host([a, b], labels: [
            .init(id: build, title: "构建应用"), .init(id: folder, title: "设计文档", relocate: true),
            .init(id: python, title: "开发环境"), .init(id: duplicate, title: "重复甲"), .init(id: duplicate, title: "重复乙")
        ], onClose: onClose)
    }

    // SwiftUI exposes the combined row label on the native row view, outside the panel's AX tree.
    private func row(_ index: Int, in panel: ReviewPanelTestHost) throws -> String {
        let table = try XCTUnwrap(panel.control(NSTableView.self))
        guard (0..<table.numberOfRows).contains(index) else { XCTFail("Missing row \(index)"); return "" }
        let view = try XCTUnwrap(table.rowView(atRow: index, makeIfNecessary: true))
        let children = try XCTUnwrap(view.accessibilityChildren() as? [NSObject])
        return children.flatMap { child in
            ["accessibilityLabel", "accessibilityValue"].compactMap { key -> String? in
                guard child.responds(to: NSSelectorFromString(key)) else { return nil }
                return child.value(forKey: key) as? String
            }
        }.joined(separator: " ")
    }

    // After replacing the List, AppKit can apply its selection after the footer has changed.
    private func waitForSelection(_ index: Int, in panel: ReviewPanelTestHost,
                                  file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while panel.control(NSTableView.self)?.selectedRow != index, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            panel.view.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(panel.control(NSTableView.self)?.selectedRow, index, file: file, line: line)
    }

    private func search(_ query: String, in panel: ReviewPanelTestHost) throws {
        let field = try XCTUnwrap(panel.control(NSSearchField.self))
        field.stringValue = query
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
    }

    private func scope(_ index: Int, in panel: ReviewPanelTestHost) throws {
        let picker = try XCTUnwrap(panel.control(NSSegmentedControl.self))
        picker.selectedSegment = index
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
    }

    func testEmptyProjectHasNoSelectionOrFilterReset() async throws {
        var closes = 0
        let panel = try await host([WorkspaceProject(name: "新项目")], labels: []) { closes += 1 }
        defer { panel.close() }
        let text = try await panel.waitFor("还没有关联资源")
        XCTAssertTrue(text.contains("1 个项目 · 0 项资源 · 0 处关联 · 0 个启动项"), text)
        XCTAssertNil(panel.control(NSTableView.self))
        XCTAssertNil(panel.button("清除筛选"))
        XCTAssertEqual(panel.buttonEnabled("查看项目"), false)
        try panel.press("关闭")
        XCTAssertEqual(closes, 1)
    }

    func testScopesResourceNameAndEmptySearchReset() async throws {
        let panel = try await library()
        defer { panel.close() }
        let text = try await panel.waitFor("匹配 6 项")
        XCTAssertTrue(text.contains("2 个项目 · 6 项资源 · 8 处关联 · 3 个启动项"), text)
        let picker = try XCTUnwrap(panel.control(NSSegmentedControl.self))
        XCTAssertEqual((0..<picker.segmentCount).compactMap { picker.label(forSegment: $0) }, ["全部", "共用", "含启动项", "需核对"])
        XCTAssertEqual(picker.selectedSegment, 0)
        try await waitForSelection(0, in: panel)
        XCTAssertTrue(try row(0, in: panel).contains("2 个项目引用 · 1 个项目设为启动项"))

        try scope(1, in: panel)
        try await panel.waitFor("匹配 2 项")
        XCTAssertTrue(try row(0, in: panel).contains("构建应用"))
        XCTAssertTrue(try row(1, in: panel).contains("来源不可用"))

        try scope(2, in: panel)
        try await panel.waitFor("匹配 3 项")
        XCTAssertTrue(try row(1, in: panel).contains("当前清单未列出"))
        XCTAssertTrue(try row(2, in: panel).contains("需重新定位"))
        try search("  构建  ", in: panel)
        try await panel.waitFor("匹配 1 项")
        XCTAssertTrue(try row(0, in: panel).contains("构建应用"))

        try scope(3, in: panel)
        try await panel.waitFor("没有匹配的资源")
        XCTAssertNil(panel.control(NSTableView.self))
        XCTAssertEqual(panel.buttonEnabled("查看项目"), false)
        try panel.press("清除筛选")
        try await panel.waitFor("匹配 6 项")
        XCTAssertEqual(panel.control(NSSearchField.self)?.stringValue, "")
        XCTAssertEqual(panel.control(NSSegmentedControl.self)?.selectedSegment, 0)

        try scope(3, in: panel)
        try await panel.waitFor("匹配 4 项")
        for (index, status) in ["来源不可用", "当前清单未列出", "需重新定位", "标识重复，无法确认"].enumerated() {
            XCTAssertTrue(try row(index, in: panel).contains(status), status)
        }
    }

    func testProjectSearchReturnAndEscapePreserveThenClearTheQueryBeforeClosing() async throws {
        var closes = 0
        let panel = try await library { closes += 1 }
        defer { panel.close() }
        try await panel.waitFor("匹配 6 项")
        try search("项目乙", in: panel)
        try await panel.waitFor("匹配 2 项")
        let editor = NSTextView()
        func command(_ selector: Selector, consumed: Bool = true) throws {
            let field = try XCTUnwrap(panel.control(NSSearchField.self))
            XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: selector), consumed)
            panel.view.layoutSubtreeIfNeeded()
        }
        editor.setMarkedText("乙", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        try command(#selector(NSResponder.cancelOperation(_:)), consumed: false)
        try command(#selector(NSResponder.insertNewline(_:)), consumed: false)
        editor.unmarkText()
        try command(#selector(NSResponder.moveDown(_:)))
        try command(#selector(NSResponder.insertNewline(_:)))
        let detail = try await panel.waitFor("返回资源列表")
        XCTAssertTrue(detail.contains("来源不可用"), detail)
        XCTAssertNil(panel.control(NSSearchField.self))
        XCTAssertTrue(try row(0, in: panel).contains("项目甲"))
        XCTAssertTrue(try row(1, in: panel).contains("不支持启动"))

        // The offscreen host is never the key window. Invoke the sheet's registered Escape action.
        try XCTUnwrap(panel.control(SearchSheetEscape.KeyView.self)?.escape)()
        try await panel.waitFor("匹配 2 项")
        XCTAssertEqual(panel.control(NSSearchField.self)?.stringValue, "项目乙")
        try await waitForSelection(1, in: panel)
        try command(#selector(NSResponder.cancelOperation(_:)))
        try await panel.waitFor("匹配 6 项")
        XCTAssertEqual(panel.control(NSSearchField.self)?.stringValue, "")
        XCTAssertEqual(closes, 0)
        try command(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(closes, 1)
    }

    func testResourcePaginationSelectsFirstRowAndReturnsToSamePage() async throws {
        let labels = (1...102).map { Usage.Label(id: ref(), title: "任务 \($0)") }
        let project = WorkspaceProject(name: String(repeating: "甲", count: 48), resources: labels.map(\.id),
                                       startup: [labels[0].id, labels[100].id])
        let panel = try await host([project], labels: labels)
        defer { panel.close() }
        try await panel.waitFor("1/2 页")
        XCTAssertEqual(panel.view.bounds.size, NSSize(width: 540, height: 460))
        XCTAssertLessThanOrEqual(panel.view.fittingSize.width, 540)
        XCTAssertLessThanOrEqual(panel.view.fittingSize.height, 460)
        XCTAssertEqual(panel.buttonEnabled("上一页"), false)
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 100)
        try panel.press("下一页")
        try await panel.waitFor("2/2 页")
        XCTAssertEqual(panel.buttonEnabled("下一页"), false)
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 2)
        try await waitForSelection(0, in: panel)
        try panel.press("查看项目")
        let detail = try await panel.waitFor("返回资源列表")
        XCTAssertTrue(detail.contains("任务 101"), detail)
        XCTAssertNil(panel.button("上一页"))
        let link = try row(0, in: panel)
        XCTAssertTrue(link.contains("资源位置 101"), link)
        XCTAssertTrue(link.contains("第 2 个启动项"), link)
        XCTAssertEqual(panel.view.bounds.size, NSSize(width: 540, height: 460))
        try panel.press("返回资源列表")
        try await panel.waitFor("2/2 页")
        try await waitForSelection(0, in: panel)
        try panel.press("上一页")
        try await panel.waitFor("1/2 页")
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 100)
    }

    func testProjectPaginationIncludesAllReferencesAndResetsOnReopen() async throws {
        let common = ref()
        let projects = (1...101).map { WorkspaceProject(name: "项目 \($0)", resources: [common]) }
        let panel = try await host(projects, labels: [.init(id: common, title: "通用任务")])
        defer { panel.close() }
        try await panel.waitFor("匹配 1 项")
        try panel.press("查看项目")
        try await panel.waitFor("1/2 页")
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 100)
        XCTAssertEqual(panel.buttonEnabled("上一页"), false)
        try panel.press("下一页")
        try await panel.waitFor("2/2 页")
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 1)
        let link = try row(0, in: panel)
        XCTAssertTrue(link.contains("项目 101"), link)
        XCTAssertTrue(link.contains("未勾选"), link)
        XCTAssertEqual(panel.buttonEnabled("下一页"), false)
        try panel.press("返回资源列表")
        try await panel.waitFor("匹配 1 项")
        XCTAssertNil(panel.button("下一页"))
        try panel.press("查看项目")
        try await panel.waitFor("1/2 页")
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 100)
    }
}
