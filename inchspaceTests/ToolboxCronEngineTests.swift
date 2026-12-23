import Foundation
import XCTest
@testable import inchspace

nonisolated final class ToolboxCronEngineTests: XCTestCase {
    private typealias Engine = ToolboxCronEngine

    private func date(_ value: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: value))
    }

    private func preview(_ expression: String, _ start: String, _ zone: String = "UTC") async throws -> [String] {
        let timeZone = try XCTUnwrap(TimeZone(identifier: zone))
        let baseline = try date(start)
        let dates = try await Engine.preview(expression, after: baseline, in: timeZone)
        XCTAssertTrue(dates.allSatisfy { $0 > baseline })
        XCTAssertEqual(dates, Array(Set(dates)).sorted())
        let formatter = ISO8601DateFormatter()
        return dates.map { formatter.string(from: $0) }
    }

    private func reject(_ expression: String, _ failure: Engine.Failure,
                        after: Date = Date(timeIntervalSince1970: 1_800_000_000), in zone: TimeZone = .gmt,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Engine.preview(expression, after: after, in: zone)
            XCTFail("Unexpected Cron results", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? Engine.Failure, failure, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("sensitive"), file: file, line: line)
        }
    }

    func testStrictlyAfterTrueInstantWithFractionalSecondsAndExactMinute() async throws {
        let date = try date("2026-06-30T23:59:00Z")
        for seconds in [0.0, 0.5, 42, 59.999] {
            let values = try await Engine.preview("* * * * *", after: date.addingTimeInterval(seconds), in: .gmt)
            XCTAssertEqual(values, (1...10).map { date.addingTimeInterval(Double($0 * 60)) })
        }
        let nearEpoch = Date(timeIntervalSinceReferenceDate: -0.00000000001)
        let values = try await Engine.preview("* * * * *", after: nearEpoch, in: .gmt)
        XCTAssertEqual(values.first, Date(timeIntervalSinceReferenceDate: 0))
    }

    func testListsRangesAndStepsAllowLeadingZerosAndDeduplicate() async throws {
        let results = try await preview("\t00,5-15/5,10,00  8,10-11\t * * 1-5 ", "2026-01-02T10:04:30Z")
        XCTAssertEqual(results, ["2026-01-02T10:05:00Z", "2026-01-02T10:10:00Z", "2026-01-02T10:15:00Z",
                                 "2026-01-02T11:00:00Z", "2026-01-02T11:05:00Z", "2026-01-02T11:10:00Z",
                                 "2026-01-02T11:15:00Z", "2026-01-05T08:00:00Z", "2026-01-05T08:05:00Z",
                                 "2026-01-05T08:10:00Z"])
        let steps = try await preview("10-59/\(Int.max) 0 1 */2 *", "2025-12-31T23:59:00Z")
        XCTAssertEqual(steps.prefix(3), ["2026-01-01T00:10:00Z", "2026-03-01T00:10:00Z", "2026-05-01T00:10:00Z"])
    }

    func testSundayAliasesAreMappedAfterExpandingRanges() async throws {
        let start = "2026-01-01T00:00:00Z"
        let zero = try await preview("0 0 * * 0", start)
        for weekday in ["7", "7,0,0", "7-7"] {
            let other = try await preview("0 0 * * \(weekday)", start)
            XCTAssertEqual(zero, other)
        }
        XCTAssertEqual(zero.first, "2026-01-04T00:00:00Z")
        let weekend = try await preview("0 0 * * 5-7/2", start)
        XCTAssertEqual(weekend.prefix(3), ["2026-01-02T00:00:00Z", "2026-01-04T00:00:00Z", "2026-01-09T00:00:00Z"])
    }

    func testDayAndWeekdayAreAlternativesUnlessEitherStartsWithAStar() async throws {
        let start = "2026-01-01T00:00:00Z"
        let mondays = try await preview("0 0 31 2 1", start)
        XCTAssertEqual(mondays.prefix(4), ["2026-02-02T00:00:00Z", "2026-02-09T00:00:00Z",
                                           "2026-02-16T00:00:00Z", "2026-02-23T00:00:00Z"])
        let all = try await preview("0 0 1-31 2 1", start)
        XCTAssertEqual(all.first, "2026-02-01T00:00:00Z")
        let expanded = try await preview("0 0 */1 2 1", start)
        XCTAssertEqual(expanded, mondays)
        let oddMondays = try await preview("0 0 */2 2 1", start)
        XCTAssertEqual(oddMondays.prefix(2), ["2026-02-09T00:00:00Z", "2026-02-23T00:00:00Z"])
        let evenWeekdays = try await preview("0 0 1 2 */2", start)
        XCTAssertEqual(evenWeekdays.prefix(2), ["2026-02-01T00:00:00Z", "2028-02-01T00:00:00Z"])
    }

    func testLeapDaysAndImpossibleDatesUseTheGregorianCalendar() async throws {
        let leap = try await preview("0 0 29 2 *", "2000-01-01T00:00:00Z")
        XCTAssertEqual(leap, stride(from: 2000, through: 2036, by: 4).map { "\($0)-02-29T00:00:00Z" })
        let missing = try await preview("* * 31 2 *", "2000-01-01T00:00:00Z")
        XCTAssertTrue(missing.isEmpty)
        let nearEnd = try await preview("0 0 29 2 *", "2095-12-31T00:00:00Z")
        XCTAssertEqual(nearEnd, ["2096-02-29T00:00:00Z"])
    }

    func testRepeatedMinutesAreInterleavedAndCanPrecedeWallClockBaseline() async throws {
        let zone = "America/New_York"
        let results = try await preview("0,30 1 * * *", "2026-11-01T04:59:00Z", zone)
        XCTAssertEqual(results.prefix(4), ["2026-11-01T05:00:00Z", "2026-11-01T05:30:00Z",
                                          "2026-11-01T06:00:00Z", "2026-11-01T06:30:00Z"])
        let inside = try await preview("0,30 1 * * *", "2026-11-01T05:40:00Z", zone)
        XCTAssertEqual(inside.prefix(2), ["2026-11-01T06:00:00Z", "2026-11-01T06:30:00Z"])
        let gap = try await preview("30 2 * * *", "2026-03-08T05:59:50Z", zone)
        XCTAssertEqual(gap.first, "2026-03-09T06:30:00Z")
    }

    func testHalfHourTransitionsSkippedDayAndQuarterHourZone() async throws {
        let fold = try await preview("45 1 * * *", "2026-04-04T13:59:50Z", "Australia/Lord_Howe")
        XCTAssertEqual(fold.prefix(2), ["2026-04-04T14:45:00Z", "2026-04-04T15:15:00Z"])
        let gap = try await preview("15 2 * * *", "2026-10-03T12:00:00Z", "Australia/Lord_Howe")
        XCTAssertEqual(gap.first, "2026-10-04T15:15:00Z")
        let skippedDay = try await preview("0 12 30 12 *", "2011-12-29T23:00:00Z", "Pacific/Apia")
        XCTAssertEqual(skippedDay.first, "2012-12-29T22:00:00Z")
        let quarter = try await preview("15 9 * * *", "2026-01-01T00:00:00Z", "Asia/Kathmandu")
        XCTAssertEqual(quarter.first, "2026-01-01T03:30:00Z")
    }

    func testHorizonUsesTheSelectedZoneCalendarDate() async throws {
        let first = try await preview("* * * * *", "1999-12-31T10:00:00Z", "Pacific/Kiritimati")
        XCTAssertEqual(first.first, "1999-12-31T10:01:00Z")
        let east = try await preview("* * * * *", "2099-12-31T09:58:59Z", "Pacific/Kiritimati")
        XCTAssertEqual(east, ["2099-12-31T09:59:00Z"])
        let west = try await preview("* * * * *", "2100-01-01T10:56:50Z", "Pacific/Pago_Pago")
        XCTAssertEqual(west, ["2100-01-01T10:57:00Z", "2100-01-01T10:58:00Z", "2100-01-01T10:59:00Z"])
        let exhausted = try await preview("* * * * *", "2100-01-01T10:59:59Z", "Pacific/Pago_Pago")
        XCTAssertTrue(exhausted.isEmpty)
    }

    func testInvalidDatesAndNonMinuteOffsetsAreRejected() async throws {
        for date in [Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: .infinity),
                     try date("1999-12-31T23:59:59Z"), try date("2100-01-01T00:00:00Z")] {
            await reject("* * * * *", .baseline, after: date)
        }
        await reject("* * * * *", .baseline, after: try date("1999-12-31T09:59:59Z"),
                     in: try XCTUnwrap(TimeZone(identifier: "Pacific/Kiritimati")))
        await reject("* * * * *", .timeZone, in: try XCTUnwrap(TimeZone(secondsFromGMT: 15 * 3_600)))
        await reject("* * * * *", .timeZone, in: try XCTUnwrap(TimeZone(secondsFromGMT: 61)))
    }

    func testOnlyFiveASCIIFieldsAreAcceptedAndDiagnosticsAvoidEchoingInput() async throws {
        for expression in ["", "* * * *", "* * * * * *", "* * * * * sensitive", "* * * * *\n", "* *\r* * *",
                           "* * * *\u{00A0}*", "＊ * * * *", "* * * * *\u{0000}", "@weekly"] {
            await reject(expression, .format)
        }
        let exact = "* * * * *" + String(repeating: " ", count: 247)
        let results = try await preview(exact, "2026-01-01T00:00:00Z")
        XCTAssertEqual(results.count, 10)
        await reject(exact + " ", .tooLong)
        await reject("* * * sensitive *", .field(.month))
    }

    func testFieldBoundsAndMalformedListsOrSteps() async {
        for item in ["-1", "+1", "60", "60-61", "1,", ",1", "1,,2", "*,1", "1,*/2", "1/2", "0-1/", "1-2/0",
                     "*/0", "*/-1", "*/2/3", "1-2-3", "3-2", "0-", "1.0", "?", "*/\(Int.max)0"] {
            await reject("\(item) * * * *", .field(.minute))
        }
        await reject("0 24 * * *", .field(.hour))
        await reject("0 0 0 * *", .field(.day))
        await reject("0 0 32 * *", .field(.day))
        await reject("0 0 1 13 *", .field(.month))
        await reject("0 0 1 0 *", .field(.month))
        await reject("0 0 * * MON", .field(.weekday))
        await reject("0 0 * * 8", .field(.weekday))
    }

    func testCancellationPrecedesParsingAndSearch() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Engine.preview("* * * * *", after: Date(timeIntervalSince1970: 1_800_000_000), in: .gmt)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled preview returned results")
        } catch is CancellationError {}
    }
}
