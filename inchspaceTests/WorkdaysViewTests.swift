import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class WorkdaysViewTests: XCTestCase {
    private let fixedDate = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 UTC

    private func makeModel() -> WorkdaysModel {
        WorkdaysModel(now: fixedDate, zone: TimeZone(secondsFromGMT: 0)!)
    }

    func testWeekdayChecksAndAccessibilityValuesTrackChangedRestDays() {
        let model = makeModel()
        let days = WorkdaysWeekday.week(restDays: model.restWeekdays)
        XCTAssertEqual(days.map(\.id), Array(1...7))
        XCTAssertEqual(days.filter(\.selected).map(\.name), ["周六", "周日"])
        XCTAssertEqual(days[5].accessibilityValue, "休息日")
        XCTAssertEqual(days[5].symbol, "checkmark.circle.fill")
        model.toggleRest(6)
        let newDays = WorkdaysWeekday.week(restDays: model.restWeekdays)
        XCTAssertEqual(newDays.filter(\.selected).map(\.name), ["周日"])
        XCTAssertEqual(newDays[5].accessibilityValue, "工作日")
        XCTAssertEqual(newDays[5].symbol, "circle")
    }

    func testSwapDatesPreservesEndpointOptionsAndMarksRangeReversed() {
        let model = makeModel()
        model.startBinding.wrappedValue = "2025-01-20"
        model.endBinding.wrappedValue = "2025-01-05"
        model.includeStart = false
        model.includeEnd = true
        XCTAssertTrue(model.reversed)
        XCTAssertFalse(model.canCalculate)
        model.swapDates()
        XCTAssertEqual(model.start, "2025-01-05")
        XCTAssertEqual(model.end, "2025-01-20")
        XCTAssertFalse(model.includeStart)
        XCTAssertTrue(model.includeEnd)
        XCTAssertFalse(model.reversed)
    }

    func testCalculateAndCopySummaryStayInMemoryAndIncludeAllCounters() async throws {
        let model = makeModel()
        model.extraRestBinding.wrappedValue = "2025-01-02\n2025-02-01"
        model.extraWorkBinding.wrappedValue = "2025-01-04\n2025-01-04"
        await model.calculate()?.value
        let output = try XCTUnwrap(model.output)
        XCTAssertEqual(output.totalDays, 31)
        XCTAssertEqual(output.addedRestDays, 1)
        XCTAssertEqual(output.outsideCount, 1)
        XCTAssertEqual(output.duplicateCount, 1)

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let revision = model.revision
        model.copy(revision: revision, to: board)
        let summary = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(summary.contains("2025-01-01"))
        XCTAssertTrue(summary.contains("工作日"))
        XCTAssertTrue(summary.contains("未自动计入法定节假日"))
        XCTAssertTrue(summary.contains("重复 1 行"))
        let first = try XCTUnwrap(model.feedback)
        XCTAssertTrue(first.success)
        model.copy(revision: revision, to: board)
        model.clearFeedback(first.id)
        XCTAssertNotEqual(model.feedback?.id, first.id)
        XCTAssertEqual(model.feedback?.success, true)

        model.leave()
        XCTAssertNil(model.output)
        XCTAssertNil(model.feedback)
        XCTAssertEqual(model.start, "2025-01-01")
        XCTAssertFalse(model.start.isEmpty)
    }

    func testErrorAndStaleCalculationAreNotShownAfterDraftChanges() async throws {
        let model = WorkdaysModel(now: fixedDate, zone: TimeZone(secondsFromGMT: 0)!, calculation: { _, _, _, _, _, _, _ in
            try await Task.sleep(for: .milliseconds(120))
            try Task.checkCancellation()
            return .init(totalDays: 1, workdays: 1, restDays: 0, addedWorkdays: 0, addedRestDays: 0,
                         unchangedCount: 0, outsideCount: 0, duplicateCount: 0)
        })
        let pending = model.calculate()
        XCTAssertTrue(model.processing)
        model.startBinding.wrappedValue = "2025-01-02"
        await pending?.value
        XCTAssertNil(model.output)
        XCTAssertFalse(model.processing)
    }

    func testViewRendersInCompactWindowWithoutTouchingStandardPasteboard() throws {
        let model = makeModel()
        let suite = "WorkdaysViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let host = NSHostingView(rootView: WorkdaysView(model: model, pasteboard: { board })
            .environment(\.compactToolHeader, true)
            .defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(x: -20_000, y: -20_000, width: 540, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.bounds.width, 540)
        XCTAssertLessThanOrEqual(host.bounds.height, 460)
        func editors(_ view: NSView) -> [NSTextView] {
            if let editor = view as? NSTextView, !editor.isFieldEditor { return [editor] }
            return view.subviews.flatMap(editors)
        }
        let fields = editors(host)
        XCTAssertEqual(Set(fields.compactMap { $0.accessibilityLabel() }), ["额外休息", "额外上班"])
        for editor in fields {
            let scroll = try XCTUnwrap(editor.enclosingScrollView)
            XCTAssertTrue(host.bounds.contains(scroll.convert(scroll.bounds, to: host)))
        }
        XCTAssertNil(board.string(forType: .string))
        window.close()
        model.leave()
    }

    func testNativeModePickerRetainsDraftAndClearsObsoleteResult() async throws {
        let model = makeModel()
        let suite = "WorkdaysViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let host = NSHostingView(rootView: WorkdaysView(model: model, pasteboard: { board })
            .environment(\.compactToolHeader, true)
            .environment(\.accessibilityEnabled, true)
            .defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(x: -20_000, y: -20_000, width: 540, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close(); model.leave() }

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func changeMode(_ segment: Int) throws {
            host.layoutSubtreeIfNeeded()
            let control = try XCTUnwrap(descendants(host).compactMap { $0 as? NSSegmentedControl }.first)
            XCTAssertEqual(control.segmentCount, 2)
            control.selectedSegment = segment
            XCTAssertTrue(control.sendAction(control.action, to: control.target))
        }
        try changeMode(1)
        XCTAssertEqual(model.mode, .projection)
        model.baseBinding.wrappedValue = "2025-01-07"
        model.direction = .backward
        model.countBinding.wrappedValue = "0004"
        model.extraRestBinding.wrappedValue = "2025-01-02"
        model.extraWorkBinding.wrappedValue = "2025-01-04"
        await model.calculate()?.value
        XCTAssertEqual(model.projection?.target, "2025-01-01")
        XCTAssertEqual(model.targetWeekday, "周三")
        let token = model.revision
        model.copy(revision: token, to: board)
        XCTAssertTrue(board.string(forType: .string)?.contains("距基准日 6 天") == true)
        let previous = board.changeCount
        try changeMode(0)
        XCTAssertEqual(model.mode, .range)
        XCTAssertEqual(model.start, "2025-01-01")
        XCTAssertFalse(model.hasResult)
        XCTAssertNil(model.feedback)
        try changeMode(1)
        XCTAssertEqual(model.base, "2025-01-07")
        XCTAssertEqual(model.count, "0004")
        XCTAssertEqual(model.extraRest, "2025-01-02")
        model.copy(revision: token, to: board)
        XCTAssertEqual(board.changeCount, previous)
    }
}
