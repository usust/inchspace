import AppKit
import Carbon.HIToolbox
import XCTest
@testable import inchspace

@MainActor
final class ToolboxTimeIntervalsViewTests: XCTestCase {
    private typealias Editor = ToolboxTextEditor.Editor

    private func host(_ session: ToolboxTimeIntervalsSession? = nil) throws -> ReviewPanelTestHost {
        try ReviewPanelTestHost(ToolboxTimeIntervalsView(session: session), width: 640, height: 470)
    }

    private func select(_ index: Int, in panel: ReviewPanelTestHost) throws {
        let picker = try XCTUnwrap(panel.control(NSSegmentedControl.self))
        if picker.selectedSegment != index {
            picker.selectedSegment = index
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
            panel.view.layoutSubtreeIfNeeded()
        }
    }

    private func type(_ text: String, in panel: ReviewPanelTestHost) throws {
        let editor = try XCTUnwrap(panel.control(Editor.self))
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        panel.view.layoutSubtreeIfNeeded()
    }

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

    private func escape(_ panel: ReviewPanelTestHost) throws {
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: UInt16(kVK_Escape)))
        // Test any competing keyboard shortcut first. In an offscreen window the key-view
        // guard can defer Escape, in which case invoke the registered action directly.
        if !panel.window.performKeyEquivalent(with: key) {
            try XCTUnwrap(panel.control(SearchSheetEscape.KeyView.self)?.escape)()
        }
    }

    func testInputFormatAndBlankLineNumbersSurviveReturnToEditing() async throws {
        let panel = try host()
        defer { panel.close() }
        try await panel.waitFor("核对间隔")
        XCTAssertEqual(panel.view.bounds.size, NSSize(width: 640, height: 470))
        let editor = try XCTUnwrap(panel.control(Editor.self))
        XCTAssertEqual(editor.accessibilityLabel(), "时间点列表")
        XCTAssertEqual(panel.buttonEnabled("核对间隔"), false)
        XCTAssertEqual(panel.buttonEnabled("清空"), false)
        XCTAssertEqual(panel.buttonEnabled("关闭"), true)
        let format = try XCTUnwrap(panel.control(NSSegmentedControl.self))
        XCTAssertEqual(format.selectedSegment, 0)
        XCTAssertEqual((0..<format.segmentCount).compactMap { format.label(forSegment: $0) }, ["Unix 秒", "Unix 毫秒", "ISO 8601"])
        let input = "0\r\n\t\n100\r0\n0"
        try select(1, in: panel)
        try type(input, in: panel)
        XCTAssertEqual(panel.buttonEnabled("核对间隔"), true)
        let submit = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: UInt16(kVK_Return)))
        XCTAssertTrue(panel.window.performKeyEquivalent(with: submit))
        let summary = try await panel.waitFor("全部（4）")
        XCTAssertTrue(summary.contains("忽略空行 1"), summary)
        XCTAssertTrue(summary.contains("倒序（1）"), summary)
        XCTAssertTrue(summary.contains("重复（2）"), summary)
        XCTAssertNil(panel.control(Editor.self))
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 4)
        let first = try row(0, in: panel)
        XCTAssertTrue(first.contains("第 1 行，UTC 1970-01-01T00:00:00.000+00:00，距上条 —，距首条 0 毫秒"), first)
        let mixed = try row(2, in: panel)
        XCTAssertTrue(mixed.contains("第 4 行，UTC 1970-01-01T00:00:00.000+00:00，距上条 -100 毫秒，距首条 0 毫秒，倒序，重复，首见于第 1 行"), mixed)
        try select(1, in: panel)
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 1)
        XCTAssertEqual(try row(0, in: panel), mixed)
        try select(2, in: panel)
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 2)
        XCTAssertEqual(try row(0, in: panel), mixed)
        let repeated = try row(1, in: panel)
        XCTAssertTrue(repeated.contains("第 5 行"), repeated)
        XCTAssertTrue(repeated.contains("距上条 0 毫秒"), repeated)
        XCTAssertFalse(repeated.contains("倒序"), repeated)
        try panel.press("返回编辑")
        try await panel.waitFor("核对间隔")
        XCTAssertEqual(panel.control(Editor.self)?.string, input)
        XCTAssertEqual(panel.control(NSSegmentedControl.self)?.selectedSegment, 1)
        try panel.press("清空")
        panel.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.control(Editor.self)?.string, "")
        XCTAssertEqual(panel.buttonEnabled("核对间隔"), false)
    }

    func testInvalidMillisecondDraftDoesNotGuessUnitsOrShowPartialRows() async throws {
        let panel = try host()
        defer { panel.close() }
        try await panel.waitFor("核对间隔")
        let input = "0\r\n\r\n0.001\n1"
        try select(1, in: panel)
        try type(input, in: panel)
        try panel.press("核对间隔")
        let issue = try await panel.waitFor("第 3 行的时间无效")
        XCTAssertTrue(issue.contains("整数 Unix 毫秒"), issue)
        XCTAssertNil(panel.control(NSTableView.self))
        XCTAssertEqual(panel.control(Editor.self)?.string, input)
        try select(0, in: panel)
        XCTAssertFalse(panel.text.contains("时间无效"))
        try panel.press("核对间隔")
        try await panel.waitFor("全部（3）")
        let second = try row(1, in: panel)
        XCTAssertTrue(second.contains("第 3 行"), second)
        XCTAssertTrue(second.contains("1970-01-01T00:00:00.001+00:00"), second)
        try select(1, in: panel)
        try await panel.waitFor("没有符合条件的时间点")
        XCTAssertNil(panel.control(NSTableView.self))
        XCTAssertNotNil(panel.control(NSSegmentedControl.self))
        try select(0, in: panel)
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 3)
    }

    func testPaginationResetsOnFilterAndPreservesThePreviousSourceTime() async throws {
        let panel = try host()
        defer { panel.close() }
        try await panel.waitFor("核对间隔")
        try select(1, in: panel)
        try type((Array(0..<200) + [0]).map(String.init).joined(separator: "\n"), in: panel)
        try panel.press("核对间隔")
        try await panel.waitFor("1/3 页")
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 100)
        XCTAssertEqual(panel.buttonEnabled("上一页"), false)
        try panel.press("下一页")
        try await panel.waitFor("2/3 页")
        let middle = try row(0, in: panel)
        XCTAssertTrue(middle.contains("第 101 行"), middle)
        try panel.press("下一页")
        try await panel.waitFor("3/3 页")
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 1)
        XCTAssertEqual(panel.buttonEnabled("下一页"), false)
        let last = try row(0, in: panel)
        XCTAssertTrue(last.contains("第 201 行"), last)
        XCTAssertTrue(last.contains("距上条 -199 毫秒"), last)
        try select(2, in: panel)
        XCTAssertNotEqual(panel.buttonEnabled("下一页"), true)
        XCTAssertEqual(try row(0, in: panel), last)
        try select(0, in: panel)
        try await panel.waitFor("1/3 页")
        try panel.press("下一页")
        try await panel.waitFor("2/3 页")
        try panel.press("上一页")
        try await panel.waitFor("1/3 页")
    }

    func testNewAnalysisStartsWithAllTimesAndTheFirstPage() async throws {
        let panel = try host()
        defer { panel.close() }
        try await panel.waitFor("核对间隔")
        try type(String(repeating: "0\n", count: 103), in: panel)
        try panel.press("核对间隔")
        try await panel.waitFor("重复（102）")
        try select(2, in: panel)
        try panel.press("下一页")
        try await panel.waitFor("2/2 页")
        try panel.press("返回编辑")
        try await panel.waitFor("核对间隔")
        try type("0\n1", in: panel)
        try panel.press("核对间隔")
        try await panel.waitFor("全部（2）")
        XCTAssertEqual(panel.control(NSSegmentedControl.self)?.selectedSegment, 0)
        XCTAssertEqual(panel.control(NSTableView.self)?.numberOfRows, 2)
        XCTAssertNotEqual(panel.buttonEnabled("上一页"), true)
    }

    func testOffsetsRevealRepeatedInstantsAndEscapeReturnsThenCloses() async throws {
        let session = ToolboxTimeIntervalsSession()
        let panel = try host(session)
        defer { panel.close() }
        try await panel.waitFor("核对间隔")
        try select(2, in: panel)
        let input = "2024-11-03T01:30:00-07:00\n2024-11-03T01:30:00-08:00\n2024-11-03T08:30:00Z"
        try type(input, in: panel)
        try panel.press("核对间隔")
        try await panel.waitFor("全部（3）")
        let repeated = try row(2, in: panel)
        XCTAssertTrue(repeated.contains("第 3 行，UTC 2024-11-03T08:30:00.000+00:00"), repeated)
        XCTAssertTrue(repeated.contains("距上条 -3600000 毫秒，距首条 0 毫秒"), repeated)
        XCTAssertTrue(repeated.contains("倒序，重复，首见于第 1 行"), repeated)
        try escape(panel)
        try await panel.waitFor("核对间隔")
        XCTAssertEqual(panel.control(Editor.self)?.string, input)
        XCTAssertEqual(panel.control(NSSegmentedControl.self)?.selectedSegment, 2)
        try escape(panel)
        XCTAssertTrue(session.input.isEmpty)
        XCTAssertNil(session.report)
    }

    func testEscapeAndCancelButtonKeepDraftWhileClosingResetsIt() async throws {
        let session = ToolboxTimeIntervalsSession { input, format in
            try await Task.sleep(for: .seconds(30))
            return try await ToolboxTimeIntervals.analyze(input, format: format)
        }
        let panel = try host(session)
        defer { panel.close() }
        try await panel.waitFor("核对间隔")
        try type("0\n1", in: panel)
        for useEscape in [false, true] {
            try panel.press("核对间隔")
            try await panel.waitFor("取消核对")
            XCTAssertTrue(session.isAnalyzing)
            XCTAssertNil(panel.control(NSTableView.self))
            if useEscape {
                try escape(panel)
            } else {
                try panel.press("取消核对")
            }
            try await panel.waitFor("核对间隔")
            XCTAssertEqual(panel.control(Editor.self)?.string, "0\n1")
            XCTAssertFalse(session.isAnalyzing)
            XCTAssertNil(session.report)
            XCTAssertNil(session.error)
        }
        try panel.press("关闭")
        XCTAssertTrue(session.input.isEmpty)
        XCTAssertNil(session.report)
    }
}
