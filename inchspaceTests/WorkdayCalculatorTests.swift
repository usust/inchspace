import Foundation
import XCTest
@testable import inchspace

nonisolated final class WorkdayCalculatorTests: XCTestCase {
    private typealias Calculator = WorkdayCalculator

    private func count(_ start: String = "2026-12-21", _ end: String = "2026-12-27",
                       includeStart: Bool = true, includeEnd: Bool = true,
                       days: Set<Int> = [6, 7], rest: String = "", work: String = "") async throws -> Calculator.Result {
        try await Calculator.calculate(start: start, end: end, includeStart: includeStart, includeEnd: includeEnd,
                                       restWeekdays: days, extraRest: rest, extraWork: work)
    }

    private func reject(_ failure: Calculator.Failure, start: String = "2026-12-21", end: String = "2026-12-27",
                        days: Set<Int> = [6, 7], rest: String = "", work: String = "",
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await count(start, end, days: days, rest: rest, work: work)
            XCTFail("Expected an error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? Calculator.Failure, failure, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("sensitive"), file: file, line: line)
        }
    }

    func testAllWeeklyPatternsAgainstGregorianCalendarAcrossReferenceDate() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let first = try XCTUnwrap(calendar.date(from: DateComponents(year: 2000, month: 12, day: 21)))
        let weekdays = (0..<27).map { offset in
            let date = first.addingTimeInterval(Double(offset * 86_400))
            return (calendar.component(.weekday, from: date) + 5) % 7 + 1
        }
        for mask in 0..<128 {
            let days = Set((1...7).filter { mask & (1 << ($0 - 1)) != 0 })
            for left in [true, false] {
                for right in [true, false] {
                    let result = try await count("2000-12-21", "2001-01-16", includeStart: left, includeEnd: right, days: days)
                    let range = weekdays.dropFirst(left ? 0 : 1).dropLast(right ? 0 : 1)
                    let rest = range.filter(days.contains).count
                    XCTAssertEqual(result.totalDays, range.count)
                    XCTAssertEqual(result.workdays, range.count - rest)
                    XCTAssertEqual(result.restDays, rest)
                }
            }
        }
    }

    func testSameDayRequiresBothEndpointsAndAdjacentExclusiveRangeIsEmpty() async throws {
        for left in [true, false] {
            for right in [true, false] {
                let result = try await count("2026-12-27", "2026-12-27", includeStart: left, includeEnd: right,
                                             work: "2026-12-27\n2026-12-27")
                let included = left && right ? 1 : 0
                XCTAssertEqual(result, .init(totalDays: included, workdays: included, restDays: 0,
                                             addedWorkdays: included, addedRestDays: 0, unchangedCount: 0,
                                             outsideCount: 1 - included, duplicateCount: 1))
            }
        }
        let empty = try await count("2026-12-21", "2026-12-22", includeStart: false, includeEnd: false,
                                    rest: "2026-12-21", work: "2026-12-22")
        XCTAssertEqual(empty.totalDays, 0)
        XCTAssertEqual(empty.outsideCount, 2)
    }

    func testFullRangeCenturyLeapRulesAndWeekdayNumbering() async throws {
        let full = try await count("1900-01-01", "2199-12-31")
        XCTAssertEqual(full.totalDays, 109_573)
        XCTAssertEqual(full.workdays, 78_267)
        XCTAssertEqual(full.restDays, 31_306)
        for (date, day) in [("1900-01-01", 1), ("2000-02-29", 2), ("2100-03-01", 1), ("2199-12-31", 2)] {
            let result = try await count(date, date, days: [day])
            XCTAssertEqual(result.restDays, 1)
        }
        await reject(.invalidStart, start: "1900-02-29")
        await reject(.invalidEnd, end: "2100-02-29")
    }

    func testStrictGregorianInputAndReversalHintOnlyForCompleteDates() async {
        for text in ["", "sensitive", "1899-12-31", "2200-01-01", "2026-02-29", "2026-04-31", "2026-00-01",
                     "2026-01-00", "2026-13-01", "2026-1-01", "2026-01-1", "2026/01/01", "2026-01-01 ",
                     " 2026-01-01", "2026-01-01\n", "２０２６-01-01", "2026-01-+1", "2026-01-0\u{0}"] {
            await reject(.invalidStart, start: text)
            await reject(.invalidEnd, end: text)
            XCTAssertFalse(Calculator.isReversed(start: text, end: "1900-01-01"))
            XCTAssertFalse(Calculator.isReversed(start: "2199-12-31", end: text))
        }
        XCTAssertTrue(Calculator.isReversed(start: "2000-03-01", end: "2000-02-29"))
        XCTAssertFalse(Calculator.isReversed(start: "2000-02-29", end: "2000-02-29"))
        XCTAssertFalse(Calculator.isReversed(start: "1900-01-01", end: "2199-12-31"))
        await reject(.reversedRange, start: "2026-12-28")
        await reject(.invalidWeekday, days: [0, 1])
        await reject(.invalidWeekday, days: [7, 8])
    }

    func testOverridesDeduplicateBeforeCountingEffectiveUnchangedAndExcludedDates() async throws {
        let rest = "\u{FEFF}\t 2026-12-22 \t\r\n2026-12-22\r2026-12-23\n\t\r2026-12-24\n2026-12-27\n2026-12-27\r"
        let work = "\u{FEFF}2026-12-26\n2026-12-25\r2026-12-25\r\n2026-12-21\n2026-12-21\n2026-12-21"
        let result = try await count(includeStart: false, includeEnd: false, rest: rest, work: work)
        XCTAssertEqual(result, .init(totalDays: 5, workdays: 2, restDays: 3, addedWorkdays: 1, addedRestDays: 3,
                                     unchangedCount: 1, outsideCount: 2, duplicateCount: 5))
        let unchanged = try await count(rest: "2026-12-26\r\n2026-12-26", work: "2026-12-21\n2026-12-21")
        XCTAssertEqual(unchanged.unchangedCount, 2)
        XCTAssertEqual(unchanged.duplicateCount, 2)
        XCTAssertEqual(unchanged.workdays, 5)
    }

    func testConflictUsesFirstPhysicalLineEvenOutsideInterval() async {
        let rest = "\u{FEFF}\r\n\t \r1900-01-01\n1900-01-01\n1900-01-02"
        let work = "\r\n2026-12-26\n\t \r\n\r 1900-01-01\t\n1900-01-02"
        await reject(.conflict(restLine: 3, workLine: 5), rest: rest, work: work)
        await reject(.conflict(restLine: 1, workLine: 1), rest: "2026-12-23", work: "2026-12-23")
    }

    func testOnlyInitialBOMAndASCIISpaceOrTabAreIgnored() async throws {
        let empty = try await count(rest: "\u{FEFF}\r\t \r\n \n", work: "\u{FEFF}")
        XCTAssertEqual(empty.duplicateCount + empty.outsideCount + empty.unchangedCount, 0)
        for value in ["sensitive", "\u{00A0}", "\u{FEFF}2026-12-22", "\u{2028}", "2026-12-21 2026-12-22", "2100-02-29"] {
            await reject(.invalidDate(.extraRest, line: 4), rest: "\r\n\n\t\r" + value)
            await reject(.invalidDate(.extraWork, line: 2), work: "\u{FEFF}2026-12-22\r\n" + value)
        }
    }

    func testLimitsCountAllPhysicalLinesAndBytesPerColumnIncludingBOM() async throws {
        let exactBytes = "\u{FEFF}" + String(repeating: " ", count: 65_533)
        _ = try await count(rest: exactBytes, work: exactBytes)
        await reject(.tooLarge(.extraRest), rest: exactBytes + " ")
        await reject(.tooLarge(.extraWork), work: exactBytes + "\t")
        for separator in ["\n", "\r", "\r\n"] {
            let lines = String(repeating: separator, count: 2_000)
            _ = try await count(rest: lines, work: lines)
            await reject(.tooManyLines(.extraRest), rest: lines + separator)
            await reject(.tooManyLines(.extraWork), work: lines + "2026-12-26")
        }
    }

    func testTwoFullColumnsOfDistinctDates() async throws {
        func list(_ year: Int) -> String {
            (0..<2_000).map { index in
                String(format: "%04d-%02d-%02d\r\n", year + index / 336, index / 28 % 12 + 1, index % 28 + 1)
            }.joined()
        }
        let result = try await count("1900-01-01", "2199-12-31", days: [], rest: list(1900), work: list(2100))
        XCTAssertEqual(result, .init(totalDays: 109_573, workdays: 107_573, restDays: 2_000, addedWorkdays: 0,
                                     addedRestDays: 2_000, unchangedCount: 2_000, outsideCount: 0, duplicateCount: 0))
    }

    func testCancellationPrecedesInputValidation() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Calculator.calculate(start: "", end: "", includeStart: true, includeEnd: true,
                                                  restWeekdays: [], extraRest: "", extraWork: "")
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled calculation returned a result")
        } catch is CancellationError {}
    }

    // A target must close an interval with exactly N workdays. Dropping it
    // must leave N−1, even when counting backwards or including the base.
    @discardableResult
    private func project(_ base: String, _ direction: Calculator.Direction, _ input: String = "1",
                         include: Bool = false, days: Set<Int> = [6, 7], rest: String = "", work: String = "",
                         file: StaticString = #filePath, line: UInt = #line) async throws -> Calculator.Projection {
        let output = try await Calculator.project(base: base, direction: direction, count: input, includeBase: include,
                                                  restWeekdays: days, extraRest: rest, extraWork: work)
        let n = try XCTUnwrap(Int(input), file: file, line: line)
        let forward = direction == .forward
        let start = forward ? base : output.target
        let end = forward ? output.target : base
        let interval = try await count(start, end, includeStart: !forward || include, includeEnd: forward || include,
                                       days: days, rest: rest, work: work)
        let shorter = try await count(start, end, includeStart: forward && include, includeEnd: !forward && include,
                                      days: days, rest: rest, work: work)
        XCTAssertEqual(output.summary, interval, file: file, line: line)
        XCTAssertEqual(interval.workdays, n, file: file, line: line)
        XCTAssertEqual(shorter.workdays, n - 1, file: file, line: line)
        XCTAssertEqual(output.elapsedDays, interval.totalDays - (include ? 1 : 0), file: file, line: line)
        return output
    }

    private func rejectProjection(_ failure: Calculator.Failure, base: String = "2026-12-21",
                                  direction: Calculator.Direction = .forward, input: String = "1", include: Bool = false,
                                  days: Set<Int> = [6, 7], rest: String = "", work: String = "",
                                  file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Calculator.project(base: base, direction: direction, count: input, includeBase: include,
                                             restWeekdays: days, extraRest: rest, extraWork: work)
            XCTFail("Expected a projection failure", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? Calculator.Failure, failure, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("sensitive"), file: file, line: line)
        }
    }

    func testProjectionCountsTheBaseOnlyWhenItIsAWorkday() async throws {
        for direction in Calculator.Direction.allCases {
            let same = try await project("2026-12-21", direction, "0001", include: true)
            XCTAssertEqual(same.target, "2026-12-21")
            XCTAssertEqual(same.weekday, 1)
            XCTAssertEqual(same.elapsedDays, 0)
            let saturday = try await project("2026-12-26", direction, include: true)
            XCTAssertEqual(saturday.target, direction == .forward ? "2026-12-28" : "2026-12-25")
            let overridden = try await project("2026-12-26", direction, include: true, work: "2026-12-26")
            XCTAssertEqual(overridden.target, "2026-12-26")
            XCTAssertEqual(overridden.weekday, 6)
            XCTAssertEqual(overridden.summary.addedWorkdays, 1)
            let skipped = try await project("2026-12-21", direction, include: true, rest: "2026-12-21")
            XCTAssertEqual(skipped.target, direction == .forward ? "2026-12-22" : "2026-12-18")
            XCTAssertEqual(skipped.summary.addedRestDays, 1)
        }
    }

    func testProjectionCrossChecksAllWeeklyPatternsInBothDirections() async throws {
        for mask in 0..<128 {
            let days = Set((1...7).filter { mask & (1 << ($0 - 1)) != 0 })
            for direction in Calculator.Direction.allCases {
                for include in [true, false] {
                    try await project("2001-01-01", direction, "2", include: include, days: days,
                                      rest: "2000-12-31\n2001-01-02\n2001-01-02",
                                      work: "2000-12-24\n2000-12-30\n2001-01-03\n2001-01-08")
                }
            }
        }
    }

    func testProjectionCountsOverridesOnlyInsideItsActualInterval() async throws {
        let output = try await project("2026-12-28", .backward, "3",
                                       rest: "\u{FEFF}\r\n2026-12-25\r2026-12-25\n2026-12-27\n1900-01-01",
                                       work: "\t2026-12-26 \n2026-12-24\r\n2026-12-28\r\n2026-12-28")
        XCTAssertEqual(output.target, "2026-12-23")
        XCTAssertEqual(output.weekday, 3)
        XCTAssertEqual(output.summary, .init(totalDays: 5, workdays: 3, restDays: 2, addedWorkdays: 1, addedRestDays: 1,
                                             unchangedCount: 2, outsideCount: 2, duplicateCount: 2))
    }

    func testProjectionLeapDaysAndBothCalendarBounds() async throws {
        for (base, expected) in [("1900-02-28", "1900-03-01"), ("2000-02-28", "2000-02-29"),
                                 ("2100-02-28", "2100-03-01")] {
            let later = try await project(base, .forward, days: [])
            let earlier = try await project(expected, .backward, days: [])
            XCTAssertEqual(later.target, expected)
            XCTAssertEqual(earlier.target, base)
        }
        for (edge, direction) in [("1900-01-01", Calculator.Direction.backward), ("2199-12-31", .forward)] {
            let same = try await project(edge, direction, include: true)
            XCTAssertEqual(same.target, edge)
            await rejectProjection(.outOfRange, base: edge, direction: direction)
            await rejectProjection(.outOfRange, base: edge, direction: direction, input: "2", include: true)
        }
        let all = Set(1...7)
        let sparse = try await project("1900-01-01", .forward, days: all, work: "2199-12-31")
        XCTAssertEqual(sparse.target, "2199-12-31")
        XCTAssertEqual(sparse.elapsedDays, 109_572)
        await rejectProjection(.outOfRange, base: "2199-12-31", direction: .backward, days: all)
        await rejectProjection(.outOfRange, base: "1900-01-01", input: "100000")
    }

    func testProjectionStrictCountAndFullValidationBeforeSearching() async throws {
        XCTAssertEqual(Calculator.countLimit, 100_000)
        let forward = try await project("1900-01-01", .forward, "100000", days: [])
        let backward = try await project("2199-12-31", .backward, "100000", include: true, days: [])
        XCTAssertEqual(forward.target, "2173-10-16")
        XCTAssertEqual(backward.target, "1926-03-19")
        try await project("2026-12-21", .forward, String(repeating: "0", count: 255) + "1")
        for invalid in ["", "sensitive", "0", "00", "-1", "+1", "100001", "1.0", "１", "1\n", " 1", "1 ",
                        String(repeating: "9", count: 100), String(repeating: "0", count: 256) + "1"] {
            await rejectProjection(.invalidCount, input: invalid)
        }
        await rejectProjection(.invalidBase, base: "1900-02-29")
        await rejectProjection(.invalidBase, base: "2200-01-01")
        await rejectProjection(.invalidWeekday, days: [0])
        await rejectProjection(.conflict(restLine: 2, workLine: 3), rest: "\n1900-01-01\n1900-01-01",
                               work: "\r\n\n1900-01-01")
        await rejectProjection(.invalidDate(.extraRest, line: 2), rest: "2199-12-30\nsensitive")
        await rejectProjection(.tooLarge(.extraWork), work: String(repeating: " ", count: 65_537))
        await rejectProjection(.tooManyLines(.extraRest), rest: String(repeating: "\r\n", count: 2_001))
    }

    func testProjectionRespectsCancellationBeforeValidationOrSearching() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Calculator.project(base: "1900-01-01", direction: .forward, count: "1", includeBase: false,
                                                restWeekdays: Set(1...7), extraRest: "", extraWork: "")
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled projection returned a target")
        } catch is CancellationError {}
    }
}
