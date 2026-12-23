import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ToolboxCronTests: XCTestCase {
    private func cron(_ name: String = "UTC", _ day: String = "2026-03-08", _ time: String = "00:00") throws -> ToolboxCron {
        let model = ToolboxCron(local: try XCTUnwrap(TimeZone(identifier: name)))
        model.expressionBinding.wrappedValue = "0 9 * * 1-5"
        model.dayBinding.wrappedValue = day
        model.timeBinding.wrappedValue = time
        return model
    }

    func testFoldRequiresExplicitSelectionAndEarlierWallTimesCanBeLaterInstants() async throws {
        let model = try cron("America/New_York", "2026-11-01", "01:40")
        model.expressionBinding.wrappedValue = "0 1 * * *"
        XCTAssertEqual(model.occurrences.map(\.offset), ["UTC-04:00", "UTC-05:00"])
        XCTAssertNil(model.selected)
        XCTAssertNil(model.preview())
        XCTAssertNil(model.output)
        let occurrences = model.occurrences
        model.choose(try XCTUnwrap(occurrences.first), revision: model.revision)
        await model.preview()?.value
        XCTAssertEqual(model.output?.baseline, "2026-11-01 周日 01:40 UTC-04:00")
        XCTAssertEqual(model.output?.rows.first, "2026-11-01 周日 01:00 UTC-05:00")
        let stale = model.revision
        model.choose(try XCTUnwrap(occurrences.last), revision: stale)
        XCTAssertNil(model.output)
        await model.preview()?.value
        XCTAssertEqual(model.output?.rows.first, "2026-11-02 周一 01:00 UTC-05:00")
        model.timeBinding.wrappedValue = "01:23"
        model.timeBinding.wrappedValue = "01:40"
        model.choose(try XCTUnwrap(occurrences.first), revision: stale)
        XCTAssertNil(model.selected)
        XCTAssertNil(model.output)
    }

    func testZoneKeepsWallTimeGapsDoNotNormalizeAndNowCanRestoreAnEmptyDraft() async throws {
        let model = try cron("Asia/Kathmandu", "2026-03-08", "02:30")
        await model.preview()?.value
        XCTAssertEqual(model.output?.rows.first, "2026-03-09 周一 09:00 UTC+05:45")
        let old = model.revision
        model.setZone(.init(try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))), revision: old)
        XCTAssertEqual(model.day, "2026-03-08")
        XCTAssertEqual(model.time, "02:30")
        XCTAssertNil(model.output)
        XCTAssertNil(model.preview())
        XCTAssertTrue(model.error?.contains("跳过") == true)
        model.setZone(.utc, revision: old)
        XCTAssertEqual(model.zone.name, "America/Los_Angeles")
        for invalid in ["1999-12-31", "2100-01-01", "2026-02-29", "2026-03-08\n"] {
            model.dayBinding.wrappedValue = invalid
            XCTAssertNil(model.preview())
            XCTAssertNotNil(model.error)
        }
        model.clear()
        XCTAssertEqual(model.zone.id, model.local.id)
        XCTAssertEqual([model.expression, model.day, model.time], ["", "", ""])
        model.useNow(Date(timeIntervalSince1970: 1_767_225_600))
        XCTAssertEqual(model.day, "2026-01-01")
        XCTAssertEqual(model.time, "05:45")
    }

    func testOnlyCurrentValidatedPreviewsCanCopyAndFeedbackIsScopedToOneCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = try cron()
        model.expressionBinding.wrappedValue = "  0\t 9 * * 1-5   "
        await model.preview()?.value
        let valid = try XCTUnwrap(model.output)
        XCTAssertEqual(valid.rows.count, 10)
        XCTAssertNil(valid.limitNote)
        model.copy(valid.id, to: board)
        let text = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(text.contains("Cron · 0 9 * * 1-5\n时区 · UTC\n基准 · 2026-03-08 周日 00:00 UTC+00:00"))
        XCTAssertTrue(valid.rows.allSatisfy { text.contains($0) })
        let first = try XCTUnwrap(model.feedback)
        model.copy(valid.id, to: board)
        model.clearFeedback(first.id)
        XCTAssertTrue(model.feedback?.success == true)
        let original = board.changeCount
        let binding = model.expressionBinding
        binding.wrappedValue = "0 9 * * *\n0 8 * * *"
        XCTAssertNil(model.feedback)
        XCTAssertNil(model.output)
        model.copy(valid.id, to: board)
        await model.preview()?.value
        XCTAssertNil(model.output)
        XCTAssertNotNil(model.error)
        binding.wrappedValue = valid.rule
        await model.preview()?.value
        let renewed = try XCTUnwrap(model.output)
        model.copy(valid.id, to: board)
        model.cancel()
        model.copy(renewed.id, to: board)
        XCTAssertEqual(board.changeCount, original)
        XCTAssertEqual(model.expression, valid.rule)
        binding.wrappedValue = "replaced"
        XCTAssertEqual(model.expression, valid.rule)
    }

    func testRangeEndIncludesOnlyRemainingRealMinutesAndCannotCopyEmptyList() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = try cron("Pacific/Kiritimati", "2099-12-31", "23:57")
        model.expressionBinding.wrappedValue = "* * * * *"
        await model.preview()?.value
        XCTAssertEqual(model.output?.rows, ["2099-12-31 周四 23:58 UTC+14:00", "2099-12-31 周四 23:59 UTC+14:00"])
        let short = try XCTUnwrap(model.output)
        model.copy(short.id, to: board)
        XCTAssertTrue(board.string(forType: .string)?.contains("截至 2099 年底仅有 2 次。") == true)
        model.timeBinding.wrappedValue = "23:59"
        await model.preview()?.value
        let empty = try XCTUnwrap(model.output)
        XCTAssertTrue(empty.rows.isEmpty)
        XCTAssertNil(empty.notice)
        let count = board.changeCount
        model.copy(empty.id, to: board)
        XCTAssertEqual(board.changeCount, count)
    }

    func testNoLateOutputAfterAnEditClearOrDepartureEvenWhenEngineIgnoresCancellation() async throws {
        actor Gate {
            private var resume: CheckedContinuation<[Date], Never>?
            private var released = false
            func wait() async -> [Date] {
                if released { return [.now] }
                return await withCheckedContinuation { resume = $0 }
            }
            func release() async {
                released = true
                resume?.resume(returning: [.now])
                resume = nil
            }
        }
        for action in ["edit", "clear", "cancel"] {
            let gate = Gate()
            let model = ToolboxCron(local: .gmt) { _, _, _ in await gate.wait() }
            model.expressionBinding.wrappedValue = "* * * * *"
            let work = try XCTUnwrap(model.preview())
            XCTAssertTrue(model.processing)
            switch action {
            case "edit": model.expressionBinding.wrappedValue = "0 0 * * *"
            case "clear": model.clear()
            default: model.cancel()
            }
            await gate.release()
            await work.value
            XCTAssertFalse(model.processing)
            XCTAssertNil(model.output)
            XCTAssertNil(model.feedback)
        }
    }

    func testNativePasteKeepsWholeInputAndRejectsExcessRatherThanRunningPrefix() async throws {
        let model = try cron()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func editor(_ view: NSView) -> ToolboxTextEditor.Editor? {
            if let editor = view as? ToolboxTextEditor.Editor { return editor }
            return view.subviews.lazy.compactMap(editor).first
        }
        let host = NSHostingView(rootView: ToolboxCronView(model: model, pasteboard: { board }).frame(width: 500, height: 330))
        host.frame.size = .init(width: 500, height: 330)
        host.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(editor(host))
        for text in ["0 9 * * *\r\n0 10 * * *", "0 9 * * *\n", "\u{FEFF}0 9 * * *", "0 9 * * *"] {
            board.clearContents()
            XCTAssertTrue(board.setData(Data(text.utf8), forType: .string))
            field.setSelectedRange(NSRange(location: 0, length: (field.string as NSString).length))
            XCTAssertTrue(field.readSelection(from: board, type: .string))
            XCTAssertTrue(model.expression.utf8.elementsEqual(text.utf8))
            await model.preview()?.value
            XCTAssertEqual(model.output != nil, text == "0 9 * * *")
        }
        let old = model.expressionBinding
        old.wrappedValue = "0 9 * * *" + String(repeating: " ", count: 256)
        XCTAssertTrue(model.expression.isEmpty)
        XCTAssertNil(model.output)
        XCTAssertTrue(model.error?.contains("256") == true)
        old.wrappedValue = "0 9 * * *"
        XCTAssertTrue(model.expression.isEmpty)
        XCTAssertLessThanOrEqual(host.fittingSize.width, 500)
    }
}
