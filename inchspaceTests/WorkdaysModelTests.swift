import AppKit
import XCTest
@testable import inchspace

@MainActor final class WorkdaysModelTests: XCTestCase {
    private let boundary = Date(timeIntervalSince1970: 1_709_251_200) // 2024-03-01 00:00 UTC

    func testDefaultMonthUsesTheLocalCalendarAndResetClearsOnlyThisDraft() throws {
        let west = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let model = WorkdaysModel(now: boundary, zone: west)
        XCTAssertEqual([model.start, model.end], ["2024-02-01", "2024-02-29"])
        let other = WorkdaysModel(now: boundary, zone: west)
        let old = model.startBinding
        let exceptions = model.extraWorkBinding
        model.includeEnd = false
        model.toggleRest(2)
        exceptions.wrappedValue = "2024-02-14"
        model.reset(now: boundary, zone: .gmt)
        exceptions.wrappedValue = "2024-02-15"
        old.wrappedValue = "2024-04-01"
        XCTAssertEqual([model.start, model.end], ["2024-03-01", "2024-03-31"])
        XCTAssertTrue(model.includeEnd && model.includeStart)
        XCTAssertEqual(model.restWeekdays, [6, 7])
        XCTAssertTrue(model.extraWork.isEmpty)
        XCTAssertNil(model.output)
        XCTAssertEqual([other.start, other.end], ["2024-02-01", "2024-02-29"])
    }

    func testSwappingDatesRetainsEndpointRolesAndCannotChangeTheWeeklyPattern() async throws {
        let model = WorkdaysModel(now: boundary, zone: .gmt)
        model.startBinding.wrappedValue = "2024-03-04"
        model.endBinding.wrappedValue = "2024-03-01"
        model.includeStart = false
        model.toggleRest(5)
        model.toggleRest(7)
        model.extraRestBinding.wrappedValue = "2024-03-03"
        XCTAssertTrue(model.reversed)
        XCTAssertFalse(model.canCalculate)
        XCTAssertNil(model.calculate())
        let stale = model.startBinding
        model.swapDates()
        stale.wrappedValue = "2025-03-01"
        XCTAssertFalse(model.reversed)
        XCTAssertEqual(model.restWeekdays, [5, 6])
        XCTAssertFalse(model.includeStart)
        XCTAssertTrue(model.includeEnd)
        await model.calculate()?.value
        let result = try XCTUnwrap(model.output)
        XCTAssertEqual([result.totalDays, result.workdays, result.restDays], [3, 1, 2])
        XCTAssertEqual(result.addedRestDays, 1)
    }

    func testRejectedPasteAndPhysicalLineErrorsCannotPublishAnOldOrPartialResult() async throws {
        let model = WorkdaysModel(now: boundary, zone: .gmt)
        model.extraRestBinding.wrappedValue = "2024-03-05"
        let before = model.extraRestBinding
        await model.calculate()?.value
        before.wrappedValue = "2024-03-06"
        XCTAssertNotNil(model.output)
        let editor = model.extraRestBinding
        editor.wrappedValue = String(repeating: "超", count: 22_000)
        XCTAssertTrue(try XCTUnwrap(model.error).contains("64 KiB"))
        XCTAssertNil(model.output)
        editor.wrappedValue = ""
        XCTAssertEqual(model.extraRest, "2024-03-05")
        model.extraWorkBinding.wrappedValue = "\r\n\nprivate-test-row"
        await model.calculate()?.value
        let error = try XCTUnwrap(model.error)
        XCTAssertTrue(error.contains("第 3 行"))
        XCTAssertFalse(error.contains("private-test-row"))
        model.extraWorkBinding.wrappedValue = "\r\n2024-03-05"
        XCTAssertNil(model.error)
        await model.calculate()?.value
        XCTAssertEqual(model.error, WorkdayCalculator.Failure.conflict(restLine: 1, workLine: 2).errorDescription)
        XCTAssertNil(model.output)
        model.startBinding.wrappedValue = String(repeating: "1", count: 257)
        XCTAssertEqual(model.start, "2024-03-01")
        XCTAssertTrue(try XCTUnwrap(model.error).contains("日期输入过长"))
    }

    func testPendingWorkIsCancelledEvenIfTheCalculationReturnsSuccessAfterAnEdit() async throws {
        let model = WorkdaysModel(now: boundary, zone: .gmt) { _, _, _, _, _, _, _ in
            .init(totalDays: 1, workdays: 1, restDays: 0, addedWorkdays: 0, addedRestDays: 0,
                  unchangedCount: 0, outsideCount: 0, duplicateCount: 0)
        }
        let changes: [() -> Void] = [
            { model.includeStart.toggle() }, { model.includeEnd.toggle() }, { model.toggleRest(2) },
            { model.extraRestBinding.wrappedValue = "2024-03-05" }, { model.extraWorkBinding.wrappedValue = "2024-03-07" },
            { model.cancel() }, { model.reset(now: self.boundary, zone: .gmt) }, { model.leave() }
        ]
        for change in changes {
            let pending = try XCTUnwrap(model.calculate())
            XCTAssertNil(model.calculate())
            change()
            XCTAssertTrue(pending.isCancelled)
            let fresh = try XCTUnwrap(model.calculate())
            await pending.value
            await fresh.value
            XCTAssertNotNil(model.output)
            XCTAssertFalse(fresh.isCancelled)
            XCTAssertNil(model.error)
            XCTAssertFalse(model.processing)
        }
    }

    func testOnlyCurrentSummaryCanCopyAndItDoesNotIncludeExceptionDates() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = WorkdaysModel(now: boundary, zone: .gmt)
        model.includeStart = false
        model.extraWorkBinding.wrappedValue = "2024-03-09\n2024-03-09\n2024-03-12\n2024-04-20"
        await model.calculate()?.value
        let token = model.revision
        model.copy(revision: token, to: board)
        let summary = try XCTUnwrap(board.string(forType: .string))
        for term in ["2024-03-01（不含）", "周六、周日", "实际补班 1 天", "范围外 1 天", "重复 1 行", "与原规则相同 1 天"] {
            XCTAssertTrue(summary.contains(term), term)
        }
        XCTAssertFalse(summary.contains("2024-03-09"))
        XCTAssertFalse(summary.contains("2024-04-20"))
        let first = try XCTUnwrap(model.feedback)
        model.copy(revision: token, to: board)
        model.clearFeedback(first.id)
        XCTAssertNotNil(model.feedback)
        let writes = board.changeCount
        model.includeStart = true
        XCTAssertNil(model.feedback)
        XCTAssertNil(model.output)
        await model.calculate()?.value
        model.copy(revision: token, to: board)
        let accepted = model.revision
        model.leave()
        model.copy(revision: accepted, to: board)
        XCTAssertEqual(board.changeCount, writes)
        XCTAssertTrue(model.extraWork.contains("2024-04-20"))
    }

    func testProjectionStartsFromCurrentRangeOnceAndKeepsItsOwnDraftAndSharedRules() async throws {
        let model = WorkdaysModel(now: boundary, zone: .gmt)
        XCTAssertEqual(model.mode, .range)
        model.startBinding.wrappedValue = "2024-03-08"
        model.endBinding.wrappedValue = "2024-03-01"
        model.includeEnd = false
        model.extraRestBinding.wrappedValue = "2024-03-11"
        let start = model.startBinding, rest = model.extraRestBinding
        XCTAssertFalse(model.canCalculate)
        model.mode = .projection
        start.wrappedValue = "old callback"
        rest.wrappedValue = "old callback"
        XCTAssertEqual(model.base, "2024-03-08")
        XCTAssertEqual(model.count, "1")
        XCTAssertEqual(model.direction, .forward)
        XCTAssertFalse(model.includeBase)
        XCTAssertFalse(model.reversed)
        XCTAssertTrue(model.canCalculate)
        await model.calculate()?.value
        XCTAssertTrue(model.hasResult)
        XCTAssertNil(model.output)
        XCTAssertEqual(model.projection?.target, "2024-03-12")
        XCTAssertEqual(model.targetWeekday, "周二")
        XCTAssertEqual(model.projection?.summary.addedRestDays, 1)
        model.leave()
        XCTAssertNil(model.targetWeekday)
        XCTAssertFalse(model.hasResult)
        model.baseBinding.wrappedValue = "2024-03-04"
        model.countBinding.wrappedValue = "0002"
        model.direction = .backward
        model.includeBase = true
        model.extraWorkBinding.wrappedValue = "2024-03-02"
        let oldCount = model.countBinding
        model.mode = .range
        oldCount.wrappedValue = "9999"
        XCTAssertEqual([model.start, model.end], ["2024-03-08", "2024-03-01"])
        XCTAssertFalse(model.includeEnd)
        XCTAssertEqual([model.extraRest, model.extraWork], ["2024-03-11", "2024-03-02"])
        model.startBinding.wrappedValue = "2024-02-29"
        await model.calculate()?.value
        XCTAssertEqual(model.output?.workdays, 1)
        model.mode = .projection
        XCTAssertNil(model.output)
        XCTAssertEqual([model.base, model.count], ["2024-03-04", "0002"])
        XCTAssertTrue(model.includeBase)
        XCTAssertEqual(model.direction, .backward)
        await model.calculate()?.value
        XCTAssertEqual(model.projection?.target, "2024-03-02")
        XCTAssertEqual(model.targetWeekday, "周六")
        model.baseBinding.wrappedValue = ""
        model.mode = .range
        model.mode = .projection
        XCTAssertTrue(model.base.isEmpty, "An explicitly cleared draft must not be seeded again")
        XCTAssertFalse(model.canCalculate)
    }

    func testProjectionRejectsInvalidAndExcessiveInputAndClearsErrorsAcrossModes() async throws {
        let model = WorkdaysModel(now: boundary, zone: .gmt)
        model.mode = .projection
        model.countBinding.wrappedValue = ""
        XCTAssertNil(model.calculate())
        for input in ["1\r\n2", " 1", "１", "100001"] {
            model.countBinding.wrappedValue = input
            await model.calculate()?.value
            XCTAssertEqual(model.error, WorkdayCalculator.Failure.invalidCount.errorDescription)
            XCTAssertFalse(model.hasResult)
        }
        model.countBinding.wrappedValue = String(repeating: "0", count: 255) + "1"
        await model.calculate()?.value
        XCTAssertEqual(model.projection?.target, "2024-03-04")
        let stale = model.countBinding
        stale.wrappedValue = String(repeating: "1", count: 257)
        XCTAssertTrue(try XCTUnwrap(model.error).contains("工作日数输入过长"))
        XCTAssertFalse(model.hasResult)
        stale.wrappedValue = "3"
        XCTAssertEqual(model.count.utf8.count, 256)
        model.baseBinding.wrappedValue = "2024-03-01\n2024-03-02"
        await model.calculate()?.value
        XCTAssertEqual(model.error, WorkdayCalculator.Failure.invalidBase.errorDescription)
        model.baseBinding.wrappedValue = "2199-12-31"
        await model.calculate()?.value
        XCTAssertEqual(model.error, WorkdayCalculator.Failure.outOfRange.errorDescription)
        model.mode = .range
        XCTAssertNil(model.error)
        XCTAssertNil(model.projection)
        XCTAssertTrue(model.canCalculate)
    }

    func testProjectionResetClearsBothDraftsWithoutChangingActiveMode() async throws {
        let model = WorkdaysModel(now: boundary, zone: .gmt)
        model.includeStart = false
        model.startBinding.wrappedValue = "2024-03-06"
        model.mode = .projection
        model.countBinding.wrappedValue = "2"
        model.direction = .backward
        model.includeBase = true
        model.toggleRest(1)
        model.extraRestBinding.wrappedValue = "2024-03-01"
        model.extraWorkBinding.wrappedValue = "2024-03-02"
        await model.calculate()?.value
        XCTAssertNotNil(model.projection)
        let oldEditor = model.baseBinding
        model.reset(now: boundary, zone: try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles")))
        oldEditor.wrappedValue = "stale"
        XCTAssertEqual(model.mode, .projection)
        XCTAssertEqual([model.base, model.count], ["2024-02-01", "1"])
        XCTAssertEqual(model.direction, .forward)
        XCTAssertFalse(model.includeBase)
        XCTAssertTrue(model.includeStart && model.includeEnd)
        XCTAssertFalse(model.hasResult)
        XCTAssertEqual([model.extraRest, model.extraWork], ["", ""])
        XCTAssertEqual(model.restWeekdays, [6, 7])
        XCTAssertEqual([model.start, model.end], ["2024-02-01", "2024-02-29"])
        model.mode = .range
        model.reset(now: boundary, zone: .gmt)
        model.startBinding.wrappedValue = "2024-03-20"
        model.mode = .projection
        XCTAssertEqual(model.base, "2024-03-20")
    }

    func testOnlyCurrentProjectionSummaryCanCopyAndDistinguishesElapsedAndCountedDays() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = WorkdaysModel(now: boundary, zone: .gmt)
        model.mode = .projection
        model.includeBase = true
        model.direction = .backward
        await model.calculate()?.value
        model.copy(revision: model.revision, to: board)
        let sameDay = try XCTUnwrap(board.string(forType: .string))
        for term in ["往前", "基准日为工作日时计入", "2024-03-01 周五", "距基准日 0 天", "累计工作日 1 天", "共计入 1 天"] {
            XCTAssertTrue(sameDay.contains(term), term)
        }
        model.direction = .forward
        XCTAssertNil(model.feedback)
        XCTAssertNil(model.projection)
        model.includeBase = false
        model.countBinding.wrappedValue = "2"
        model.extraWorkBinding.wrappedValue = "2024-03-02\n2024-03-02\n2024-04-12"
        model.extraRestBinding.wrappedValue = "2024-03-04"
        await model.calculate()?.value
        let token = model.revision
        model.copy(revision: token, to: board)
        let summary = try XCTUnwrap(board.string(forType: .string))
        for term in ["往后", "不计基准日", "2024-03-05 周二", "距基准日 4 天", "累计工作日 2 天", "实际补班 1 天",
                     "额外休息 1 天", "重复 1 行", "范围外 1 天", "未自动计入法定节假日"] {
            XCTAssertTrue(summary.contains(term), term)
        }
        for privateDate in ["2024-03-02", "2024-03-04", "2024-04-12"] {
            XCTAssertFalse(summary.contains(privateDate))
        }
        let changes = board.changeCount
        model.mode = .range
        XCTAssertNil(model.feedback)
        await model.calculate()?.value
        model.copy(revision: token, to: board)
        model.mode = .projection
        await model.calculate()?.value
        model.copy(revision: token, to: board)
        let latest = model.revision
        model.leave()
        model.copy(revision: latest, to: board)
        XCTAssertEqual(board.changeCount, changes)
    }

    func testProjectionDoesNotPublishLateSuccessOrFailureOverOtherMode() async throws {
        actor DelayedProjection {
            var pending: CheckedContinuation<WorkdayCalculator.Projection, Error>?
            func run() async throws -> WorkdayCalculator.Projection {
                try await withCheckedThrowingContinuation { pending = $0 }
            }
            var started: Bool { pending != nil }
            func finish(_ result: Result<WorkdayCalculator.Projection, Error>) {
                pending?.resume(with: result)
                pending = nil
            }
        }
        let projection = try await WorkdayCalculator.project(base: "2024-03-01", direction: .forward, count: "1",
                                                           includeBase: false, restWeekdays: [6, 7], extraRest: "", extraWork: "")
        let delayed = DelayedProjection()
        let model = WorkdaysModel(now: boundary, zone: .gmt, projection: { _, _, _, _, _, _, _ in
            try await delayed.run()
        }, calculation: { _, _, _, _, _, _, _ in projection.summary })
        for operation in ["mode", "cancel", "leave", "direction", "base", "count", "include", "reset"] {
            model.mode = .projection
            let task = try XCTUnwrap(model.calculate())
            let limit = ContinuousClock.now + .seconds(3)
            while !(await delayed.started) {
                guard ContinuousClock.now < limit else { throw CocoaError(.coderValueNotFound) }
                await Task.yield()
            }
            switch operation {
            case "mode": model.mode = .range
            case "cancel": model.cancel()
            case "leave": model.leave()
            case "direction": model.direction = .backward
            case "base": model.baseBinding.wrappedValue = "2024-03-07"
            case "count": model.countBinding.wrappedValue = "7"
            case "include": model.includeBase.toggle()
            default: model.reset(now: boundary, zone: .gmt)
            }
            XCTAssertTrue(task.isCancelled, operation)
            XCTAssertFalse(model.processing)
            model.mode = .range
            await model.calculate()?.value
            await delayed.finish(operation == "mode" ? .success(projection) : .failure(WorkdayCalculator.Failure.outOfRange))
            await task.value
            XCTAssertEqual(model.output, projection.summary)
            XCTAssertNil(model.projection)
            XCTAssertNil(model.error)
            XCTAssertFalse(model.processing)
        }
    }
}
