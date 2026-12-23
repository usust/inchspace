import XCTest
@testable import inchspace

nonisolated final class ToolboxTimeIntervalsTests: XCTestCase {
    private typealias Intervals = ToolboxTimeIntervals

    private func rejected(_ text: String, _ format: Intervals.Format, containing hint: String,
                          file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Intervals.analyze(text, format: format)
            XCTFail("Invalid input returned a report", file: file, line: line)
        } catch let error as Intervals.Failure {
            let message = error.errorDescription ?? ""
            XCTAssertTrue(message.contains(hint), message, file: file, line: line)
            XCTAssertFalse(message.contains("PrivateValue"), file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("PrivateValue"), file: file, line: line)
        } catch {
            XCTFail("Expected an error with a safe explanation", file: file, line: line)
        }
    }

    func testMixedPhysicalLinesSkipOnlyBlanksAndUseTheFirstMatchingSourceLine() async throws {
        let text = "\u{FEFF}\t \r\n -0.001 \r\n\r\t+0.10\n-0.001\n-0.001\r\n0.100\r \t\n"
        let report = try await Intervals.analyze(text, format: .seconds)
        XCTAssertEqual(report.ignoredLines, 3)
        XCTAssertEqual(report.rows.map(\.id), [2, 4, 5, 6, 7])
        XCTAssertEqual(report.rows.map(\.previous), [nil, 101, -101, 0, 101])
        XCTAssertEqual(report.rows.map(\.fromFirst), [0, 101, 0, 0, 101])
        XCTAssertEqual(report.rows.map(\.firstOccurrence), [nil, nil, 2, 2, 4])
        XCTAssertEqual(report.rows.first?.utc, "1969-12-31T23:59:59.999+00:00")
        XCTAssertEqual(report.rows.last?.utc, "1970-01-01T00:00:00.100+00:00")
        let repeats = report.rows.filter { $0.firstOccurrence != nil }
        XCTAssertEqual(repeats.map(\.previous), [-101, 0, 101])
        XCTAssertEqual(repeats.map(\.firstOccurrence), [2, 2, 4])
        let again = try await Intervals.analyze(text, format: .seconds)
        XCTAssertNotEqual(report.id, again.id)
    }

    func testUnixUnitsAreExplicitAndNegativeZeroAndLeadingZerosAreExact() async throws {
        let input = "\u{FEFF}001\n0\n-0\n-1\n+1"
        let seconds = try await Intervals.analyze(input, format: .seconds)
        let milliseconds = try await Intervals.analyze(input, format: .milliseconds)
        XCTAssertEqual(seconds.rows.map(\.previous), [nil, -1000, 0, -1000, 2000])
        XCTAssertEqual(milliseconds.rows.map(\.previous), [nil, -1, 0, -1, 2])
        XCTAssertEqual(milliseconds.rows.map(\.fromFirst), [0, -1, -1, -2, 0])
        XCTAssertEqual(milliseconds.rows.map(\.firstOccurrence), [nil, nil, 2, nil, 1])
        XCTAssertEqual(milliseconds.ignoredLines, 0)
        let timestamp = try ToolboxTimestamp("-0.123", milliseconds: false)
        XCTAssertEqual(timestamp.epochMilliseconds, -123)
    }

    func testISOUsesOffsetsAcrossDaylightSavingAndDetectsNonadjacentDuplicateInstants() async throws {
        let text = """
        2024-03-10T01:59:59.999-08:00
        2024-03-10T03:00:00-07:00
        2024-11-03T01:30:00-07:00
        2024-11-03T01:30:00-08:00
        2024-11-03T08:30:00Z
        2024-03-10T15:45:00.0+05:45
        """
        let rows = try await Intervals.analyze(text, format: .iso8601).rows
        XCTAssertEqual(rows.map(\.firstOccurrence), [nil, nil, nil, nil, 3, 2])
        XCTAssertEqual(rows[1].previous, 1)
        XCTAssertEqual(rows[3].previous, 3_600_000)
        XCTAssertEqual(rows[4].previous, -3_600_000)
        XCTAssertEqual(rows[4].utc, "2024-11-03T08:30:00.000+00:00")
        XCTAssertEqual(rows[5].fromFirst, 1)
        XCTAssertEqual(rows[5].utc, rows[1].utc)
    }

    func testBatchAndSingleValueShareGregorianRulesIncludingHistoricalOffsetSeconds() async throws {
        let values = ["0001-01-01T00:00:00Z", "0400-02-29T00:00:00Z", "1500-03-01T00:00:00Z",
                      "1582-10-04T23:59:59.999Z", "1582-10-05T08:05:43+08:05:43",
                      "1582-10-13T16:07:02-07:52:58", "1582-10-15T00:00:00Z", "1600-02-29T00:00:00Z",
                      "1970-01-01T14:00:00.1+14:00", "1969-12-31T10:00:00.10-14:00", "9999-12-31T23:59:59.999Z"]
        let text = values.map { " \t\($0)\t" }.joined(separator: "\r")
        let rows = try await Intervals.analyze(text, format: .iso8601).rows
        let single = try values.map { try ToolboxTimestamp(iso8601: $0) }
        XCTAssertEqual(rows.map(\.utc), single.map { $0.isoDate(in: .gmt) })
        XCTAssertEqual(rows.map(\.fromFirst), single.map { $0.epochMilliseconds - single[0].epochMilliseconds })
        XCTAssertEqual(rows[4].previous, 1)
        XCTAssertEqual(rows[6].previous, 86_400_000)
        XCTAssertEqual(rows[9].firstOccurrence, 9)
    }

    func testFullSupportedRangeUsesSignedIntegerMillisecondsInBothDirections() async throws {
        let input = "253402300799999\n-62135596800000\n253402300799999\n253402300799998"
        let rows = try await Intervals.analyze(input, format: .milliseconds).rows
        let span: Int64 = 315_537_897_599_999
        XCTAssertEqual(rows.map(\.previous), [nil, -span, span, -1])
        XCTAssertEqual(rows.map(\.fromFirst), [0, -span, 0, -1])
        XCTAssertEqual(rows.first?.utc, "9999-12-31T23:59:59.999+00:00")
        XCTAssertEqual(rows[1].utc, "0001-01-01T00:00:00.000+00:00")
        XCTAssertEqual(rows.last?.utc, "9999-12-31T23:59:59.998+00:00")
    }

    func testFirstBadPhysicalLineRejectsTheEntireReportWithoutLeakingInput() async {
        for bad in ["0.0001", "1.", "1e3", "-62135596800.001", "253402300800", "1\t2", "−1", "２０",
                    "\u{FEFF}0", "\u{00A0}1", "2\u{2028}", "1\u{85}", "PrivateValue", "a=123"] {
            await rejected("0\r\n\t\n1\r\(bad)\nPrivateValue", .seconds, containing: "第 4 行")
        }
        for bad in ["1.0", "-62135596800001", "253402300800000", String(Int64.max), "1970-01-01T00:00:00Z"] {
            await rejected("0\n\(bad)\n1", .milliseconds, containing: "第 2 行")
        }
        for bad in ["1970-01-01T00:00:00", "2024-01-01T00:00:00.0001Z", "1500-02-29T00:00:00Z",
                    "1900-02-29T00:00:00Z", "2024-02-30T00:00:00Z", "2024-01-01T23:59:60Z",
                    "1970-01-01T00:00:00+14:00:01", "0001-01-01T00:00:00+00:01", "9999-12-31T23:59:59-00:01",
                    "123", "PrivateValue"] {
            await rejected("\u{FEFF} \n2024-02-29T00:00:00Z\n\(bad)", .iso8601, containing: "第 3 行")
        }
    }

    func testAtLeastTwoPointsAndLimitsApplyToRawBytesAndPhysicalLines() async throws {
        for input in ["", "\u{FEFF}", " \t\r\n", "\n1\n\n", "0\n"] {
            await rejected(input, .seconds, containing: "至少")
        }
        let limit = Intervals.byteLimit
        XCTAssertEqual(limit, 256 * 1024)
        let exact = "\u{FEFF}" + String(repeating: " ", count: limit - 7) + "\n0\n1"
        XCTAssertEqual(exact.utf8.count, limit)
        let report = try await Intervals.analyze(exact, format: .milliseconds)
        XCTAssertEqual(report.ignoredLines, 1)
        await rejected(exact + "\n", .milliseconds, containing: "256 KiB")
        XCTAssertEqual(Intervals.lineLimit, 2_000)
        for ending in ["\n", "\r", "\r\n"] {
            let lines = String(repeating: ending, count: 1_998) + "0" + ending + "1" + ending
            let valid = try await Intervals.analyze(lines, format: .seconds)
            XCTAssertEqual(valid.rows.map(\.id), [1_999, 2_000])
            XCTAssertEqual(valid.ignoredLines, 1_998)
            await rejected(lines + ending, .seconds, containing: "第 2001 行")
        }
    }

    func testTwoThousandConsecutiveISOInstantsKeepEveryMillisecond() async throws {
        let values = (0..<2_000).map { index in
            "2026-01-02T05:16:" + String(format: "%02d.%03d+08:00", index / 1_000, index % 1_000)
        }
        let report = try await Intervals.analyze(values.joined(separator: "\r\n"), format: .iso8601)
        XCTAssertEqual(report.rows.count, 2_000)
        XCTAssertEqual(report.ignoredLines, 0)
        XCTAssertTrue(report.rows.dropFirst().allSatisfy { $0.previous == 1 })
        XCTAssertTrue(report.rows.allSatisfy { $0.firstOccurrence == nil && $0.fromFirst == Int64($0.id - 1) })
        XCTAssertEqual(Set(report.rows.map(\.utc)).count, 2_000)
        XCTAssertEqual(report.rows.last?.utc, "2026-01-01T21:16:01.999+00:00")
    }

    func testCancellationPrecedesParsingAndOutputForEveryFormat() async throws {
        for format in Intervals.Format.allCases {
            let value = format == .iso8601 ? "1970-01-01T00:00:00Z" : "0"
            for input in ["", String(repeating: value + "\n", count: Intervals.lineLimit)] {
                let cancelled = Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return try await Intervals.analyze(input, format: format)
                }
                do {
                    _ = try await cancelled.value
                    XCTFail("Cancelled analysis returned a report")
                } catch is CancellationError {}
            }
        }
    }
}
