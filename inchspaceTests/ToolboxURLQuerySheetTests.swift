import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ToolboxURLQuerySheetTests: XCTestCase {
    private typealias Audit = ToolboxURLParameterAudit

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    func testCompactEditorLeavesNoAddressEditorInReportAndHidesOnFocusLoss() async throws {
        let model = ToolboxURLQueryModel()
        let suite = "ToolboxURLQuerySheetTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = NSHostingView(rootView: ToolboxURLQuerySheet(model: model).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(x: -20_000, y: -20_000, width: 540, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.close(); model.leave() }

        XCTAssertEqual(host.bounds.size, .init(width: 540, height: 460))
        let editors = views(NSTextView.self, in: host).filter { !$0.isFieldEditor }
        XCTAssertEqual(Set(editors.compactMap { $0.accessibilityLabel() }), ["A 侧网址", "B 侧网址（可选）"])
        model.aBinding.wrappedValue = "https://example.com/?value=synthetic-hidden"
        await model.compare().value
        let report = try XCTUnwrap(model.report)
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(views(NSTextView.self, in: host).contains { !$0.isFieldEditor })
        XCTAssertEqual(views(NSTableView.self, in: host).first?.numberOfRows, 1)
        model.toggleReveal(1, reportID: report.id)
        XCTAssertTrue(model.isRevealed)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertFalse(model.isRevealed)
        XCTAssertEqual(model.report?.id, report.id)
        model.toggleReveal(1, reportID: report.id)
        window.close()
        XCTAssertNil(model.report)
        XCTAssertTrue(model.a.isEmpty)
    }

    func testValuesStayHiddenUntilSelectedRowIsExplicitlyRevealed() async throws {
        let model = ToolboxURLQueryModel()
        model.aBinding.wrappedValue = "https://example.com/p?x=one&x=&onlyA"
        model.bBinding.wrappedValue = "https://example.com/p?x=one&x=two&onlyB=v"
        await model.compare().value
        let report = try XCTUnwrap(model.report)
        let first = try XCTUnwrap(report.rows.first)
        XCTAssertEqual(first.key, "x")
        XCTAssertNil(model.displayValue(.a, for: first.id, reportID: report.id))

        model.toggleReveal(first.id, reportID: report.id)
        XCTAssertEqual(model.displayValue(.a, for: first.id, reportID: report.id), "one")
        XCTAssertEqual(model.displayValue(.b, for: first.id, reportID: report.id), "one")

        let second = try XCTUnwrap(report.rows.dropFirst().first)
        model.select(second.id, reportID: report.id)
        XCTAssertNil(model.displayValue(.a, for: first.id, reportID: report.id))
        XCTAssertNil(model.displayValue(.a, for: second.id, reportID: report.id))
        model.toggleReveal(second.id, reportID: report.id)
        XCTAssertEqual(model.displayValue(.a, for: second.id, reportID: report.id), "")
        XCTAssertEqual(model.displayValue(.b, for: second.id, reportID: report.id), "two")
        model.hideValues()
        XCTAssertNil(model.displayValue(.a, for: second.id, reportID: report.id))
        model.leave()
    }

    func testQueryStatusAndPositionMetadataRemainVisibleWithoutValues() async throws {
        let model = ToolboxURLQueryModel()
        model.aBinding.wrappedValue = "https://example.com/p?foo&foo=&same=1"
        model.bBinding.wrappedValue = "https://example.com/p?foo=&same=1&extra=v"
        await model.compare().value
        let rows = try XCTUnwrap(model.report?.rows)
        XCTAssertEqual(rows.map(\.key), ["foo", "foo", "same", "extra"])
        XCTAssertEqual(rows.map(\.occurrence), [1, 2, 1, 1])
        XCTAssertEqual(rows[0].a?.value, nil)
        XCTAssertEqual(rows[0].b?.value, "")
        XCTAssertFalse(rows[0].moved)
        XCTAssertTrue(rows[2].moved)
        let presentation = rows.map(URLQueryRow.init)
        XCTAssertFalse(presentation[0].canReveal)
        XCTAssertTrue(presentation[0].positions.contains("无等号"))
        XCTAssertTrue(presentation[0].positions.contains("空值（0 字节）"))
        XCTAssertEqual(presentation[2].status, "值相同 · 位置不同")
        XCTAssertEqual(rows[2].status, .same)
        XCTAssertEqual(rows[3].status, .onlyB)
        XCTAssertEqual(Audit.display("a\\b\t\u{202E}"), "a\\\\b\\u{9}\\u{202E}")
        model.leave()
    }

    func testFormToggleInvalidatesReportAndKeepsDrafts() async throws {
        let model = ToolboxURLQueryModel()
        model.aBinding.wrappedValue = "https://example.com/p?a+b=c+d"
        await model.compare().value
        XCTAssertNotNil(model.report)
        model.form = true
        XCTAssertNil(model.report)
        XCTAssertEqual(model.a, "https://example.com/p?a+b=c+d")
        await model.compare().value
        let report = try XCTUnwrap(model.report)
        XCTAssertTrue(report.form)
        model.clear()
        XCTAssertTrue(model.a.isEmpty)
        XCTAssertFalse(model.form)
        XCTAssertNil(model.report)
    }

    func testPresentationOmitsValuesAndAbsentSecondSide() async throws {
        let report = try await Audit.compare("https://example.com/?test=synthetic-hidden&x=中文#ignore")
        let rows = report.rows.map(URLQueryRow.init)
        XCTAssertEqual(rows[0].status, "")
        XCTAssertEqual(rows[1].positions, "A 第 2 项 · 6 字节")
        XCTAssertTrue(rows[0].canReveal)
        XCTAssertFalse(String(reflecting: rows).contains("synthetic-hidden"))
        XCTAssertTrue(URLQueryRow.summary(.a, report.a).contains("已忽略 #"))
        let empty = try await Audit.compare("https://example.com/", "https://example.com/?")
        XCTAssertEqual(URLQueryRow.summary(.a, empty.a), "A · 无 ?")
        XCTAssertEqual(URLQueryRow.summary(.b, try XCTUnwrap(empty.b)), "B · 仅有 ?，查询为空")
    }

    func testMultibyteKeysDoNotRepeatOverlappingPartsAndLongKeysHaveFullDetail() async throws {
        let compact = String(repeating: "键", count: 54)
        let long = String(repeating: "k", count: 32_700) + "end"
        let report = try await Audit.compare("https://sample.invalid/?\(compact)=1", "https://sample.invalid/?\(long)=2")
        let rows = report.rows.map(URLQueryRow.init)
        XCTAssertEqual(rows[0].keyPreview, compact)
        XCTAssertLessThan(rows[1].keyPreview.count, 100)
        XCTAssertTrue(rows[1].keyPreview.hasSuffix("end"))
        XCTAssertEqual(rows[1].key, long)
    }
}
