import XCTest
@testable import inchspace

@MainActor
final class ToolboxTimestampTests: XCTestCase {
    func testSwitchingUnitsPreservesFractionalSecondsAcrossEpoch() throws {
        for (milliseconds, seconds, iso) in [
            ("1700000000178", "1700000000.178", "2023-11-14T22:13:20.178+00:00"),
            ("-1234", "-1.234", "1969-12-31T23:59:58.766+00:00"),
            ("-1", "-0.001", "1969-12-31T23:59:59.999+00:00"),
            ("0", "0", "1970-01-01T00:00:00.000+00:00"),
            ("1", "0.001", "1970-01-01T00:00:00.001+00:00"),
            ("-62135596800000", "-62135596800", "0001-01-01T00:00:00.000+00:00"),
            ("253402300799999", "253402300799.999", "9999-12-31T23:59:59.999+00:00")
        ] {
            let model = DeveloperToolbox()
            model.timestamp = milliseconds
            model.convertTime()
            let date = try XCTUnwrap(model.date)
            XCTAssertEqual(model.isoDate(in: .gmt), iso)
            model.milliseconds = false
            XCTAssertEqual(model.timestamp, seconds)
            XCTAssertEqual(model.timestampToCopy, seconds)
            model.convertTime()
            XCTAssertEqual(model.date, date)
            model.milliseconds = true
            model.useDate(date)
            XCTAssertEqual(model.timestampToCopy, milliseconds)
        }
    }

    func testInvalidInputAndClearNeverCopyPreviousOutput() {
        let model = DeveloperToolbox()
        model.mode = .time
        XCTAssertNotNil(model.timestampToCopy)
        for invalid in ["", "x", "123.456", "-", "--1", "1e20", "+-1", "-62135596800001", "253402300800000", String(Int64.max)] {
            model.timestamp = invalid
            XCTAssertNil(model.timestampToCopy)
            XCTAssertNil(model.isoDate(in: .gmt))
            model.convertTime()
            XCTAssertNotNil(model.error)
            XCTAssertNil(model.pickerDate)
            XCTAssertNil(model.isoDate(in: .gmt))
        }
        model.timestamp = "-0.125"
        model.milliseconds = false
        XCTAssertEqual(model.timestamp, "-0.125")
        model.convertTime()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.timestampToCopy, "-0.125")
        model.clearTime()
        model.mode = .url
        model.mode = .time
        XCTAssertEqual(model.timestamp, "")
        XCTAssertNil(model.timestampToCopy)
        XCTAssertNil(model.isoDate(in: .gmt))
    }

    func testSecondsInputPaddingAndPrecision() throws {
        let model = DeveloperToolbox()
        model.milliseconds = false
        for (input, output) in [("  +1.1 ", "1.100"), ("-1.02", "-1.020"), ("-0.000", "0"), ("0001", "1")] {
            model.timestamp = input
            model.convertTime()
            XCTAssertEqual(model.timestampToCopy, output)
        }
        for invalid in ["1.2345", "1.2.3", "1.", "1.+12", "1.-2", String(Int64.max), "253402300800"] {
            XCTAssertThrowsError(try DeveloperToolbox.parseTime(invalid, milliseconds: false))
        }
    }

    func testEditingWholeSecondsPreservesMillisecondsBeforeAndAfterEpoch() throws {
        let model = DeveloperToolbox()
        model.timestamp = "-1"
        model.convertTime()
        XCTAssertEqual(model.pickerDate, Date(timeIntervalSince1970: -1))
        model.editDate(try XCTUnwrap(model.pickerDate).addingTimeInterval(2))
        XCTAssertEqual(model.timestampToCopy, "1999")
        XCTAssertEqual(model.isoDate(in: .gmt), "1970-01-01T00:00:01.999+00:00")
        model.editDate(try XCTUnwrap(model.pickerDate).addingTimeInterval(-2))
        XCTAssertEqual(model.timestampToCopy, "-1")
    }

    func testExplicitOffsetAndDaylightSavingDependOnInstant() throws {
        let model = DeveloperToolbox()
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let kathmandu = try XCTUnwrap(TimeZone(secondsFromGMT: 20_700))
        model.useDate(Date(timeIntervalSince1970: 1_710_064_799))
        XCTAssertEqual(model.isoDate(in: losAngeles), "2024-03-10T01:59:59.000-08:00")
        model.useDate(Date(timeIntervalSince1970: 1_710_064_800))
        XCTAssertEqual(model.isoDate(in: losAngeles), "2024-03-10T03:00:00.000-07:00")
        XCTAssertEqual(model.isoDate(in: kathmandu), "2024-03-10T15:45:00.000+05:45")
        XCTAssertEqual(model.timestampToCopy, "1710064800000")
    }

    func testISOInputTakesItsOwnOffsetAndPreservesExactMilliseconds() throws {
        let model = DeveloperToolbox()
        model.mode = .time
        model.utc = true
        for (iso, milliseconds) in [
            ("  1970-01-01T00:00:00Z\n", "0"),
            ("1970-01-01T05:45:00.1+05:45", "100"),
            ("1969-12-31T10:00:00.02-14:00", "20"),
            ("1970-01-01T14:00:00.001+14:00", "1"),
            ("2024-03-10T01:59:59-08:00", "1710064799000"),
            ("2024-03-10T03:00:00-07:00", "1710064800000"),
            ("1969-12-31T23:59:59.999Z", "-1")
        ] {
            model.isoTime = iso
            model.convertISOTime()
            XCTAssertNil(model.error, iso)
            XCTAssertEqual(model.timestampToCopy, milliseconds, iso)
            XCTAssertEqual(model.isoTime, model.isoDate(in: .gmt))
        }
        XCTAssertEqual(model.isoTime, "1969-12-31T23:59:59.999+00:00")
        model.milliseconds = false
        XCTAssertEqual(model.timestamp, "-0.001")
        model.editDate(try XCTUnwrap(model.pickerDate).addingTimeInterval(1))
        XCTAssertEqual(model.timestampToCopy, "0.999")
    }

    func testISOUsesGregorianRulesAcrossCalendarReformAndRangeBoundaries() throws {
        let model = DeveloperToolbox()
        model.utc = true
        for (iso, milliseconds) in [
            ("0001-01-01T00:00:00Z", "-62135596800000"),
            ("0400-02-29T00:00:00Z", "-49539340800000"),
            ("1500-03-01T00:00:00Z", "-14826672000000"),
            ("1582-10-04T00:00:00Z", "-12220243200000"),
            ("1582-10-05T08:05:43+08:05:43", "-12220156800000"),
            ("1582-10-13T16:07:02-07:52:58", "-12219379200000"),
            ("1582-10-15T00:00:00Z", "-12219292800000"),
            ("1600-02-29T00:00:00Z", "-11670998400000"),
            ("9999-12-31T23:59:59.999Z", "253402300799999")
        ] {
            model.isoTime = iso
            model.convertISOTime()
            XCTAssertEqual(model.timestampToCopy, milliseconds, iso)
            XCTAssertEqual(model.pickerDate == nil, iso < "1582-10-15", iso)
            for id in ["UTC", "Asia/Shanghai", "America/Los_Angeles", "Asia/Kathmandu"] {
                let zone = try XCTUnwrap(TimeZone(identifier: id))
                let formatted = try XCTUnwrap(model.isoDate(in: zone))
                XCTAssertEqual(try ToolboxTimestamp(iso8601: formatted).text(milliseconds: true), milliseconds, formatted)
            }
        }
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3_600))
        XCTAssertEqual(model.isoDate(in: east), "9999-12-31T23:59:59.999+00:00")
    }

    func testISORejectsInvalidDatesOffsetsAndExcessPrecisionWithoutRounding() {
        for invalid in [
            "", "2024-01-01", "2024-01-01T00:00:00", "2024-01-01 00:00:00Z", "2024-1-01T00:00:00Z",
            "0000-12-31T23:59:59Z", "0001-01-01T00:00:00+00:01", "9999-12-31T23:59:59.999-00:01",
            "1500-02-29T00:00:00Z", "1900-02-29T00:00:00Z", "2023-02-29T00:00:00Z", "2024-04-31T00:00:00Z",
            "2024-01-01T24:00:00Z", "2024-01-01T23:60:00Z", "2024-01-01T23:59:60Z",
            "2024-01-01T00:00:00.Z", "2024-01-01T00:00:00.0000Z", "2024-01-01T00:00:00.9999Z",
            "2024-01-01T00:00:00+0800", "2024-01-01T00:00:00+13:60", "2024-01-01T00:00:00-08:00:60",
            "2024-01-01T00:00:00+14:00:01", "2024-01-01T00:00:00-14:01", "2024-01-01T00:00:00Zsuffix"
        ] {
            XCTAssertThrowsError(try ToolboxTimestamp(iso8601: invalid), invalid)
        }
    }

    func testTimeDraftsInvalidateBothOutputsAndSurviveSwitchesAndErrors() {
        let model = DeveloperToolbox()
        model.mode = .time
        model.isoTime = "partial"
        XCTAssertNil(model.date)
        XCTAssertNil(model.pickerDate)
        XCTAssertNil(model.timestampToCopy)
        XCTAssertEqual(model.timestamp, "")
        XCTAssertNil(model.isoDate(in: .gmt))
        model.mode = .json
        model.mode = .time
        XCTAssertEqual(model.isoTime, "partial")
        model.timestamp = "-0.001"
        model.utc = true
        model.milliseconds = false
        model.convertISOTime()
        XCTAssertNotNil(model.error)
        XCTAssertTrue(model.hasBothTimeDrafts)
        model.mode = .url
        model.mode = .time
        model.editDate(.now) // A late picker callback cannot replace drafts.
        XCTAssertEqual(model.isoTime, "partial")
        XCTAssertEqual(model.timestamp, "-0.001")
        XCTAssertNil(model.timestampToCopy)
        XCTAssertNil(model.isoDate(in: .gmt))
        model.convertTime()
        XCTAssertFalse(model.hasBothTimeDrafts)
        XCTAssertEqual(model.isoTime, "1969-12-31T23:59:59.999+00:00")
        model.timestamp = "broken"
        XCTAssertEqual(model.isoTime, "")
        model.isoTime = "1970-01-01T08:00:00+08:00"
        model.convertISOTime()
        XCTAssertEqual(model.timestampToCopy, "0")
        model.isoTime = "draft"
        model.useDate(Date(timeIntervalSince1970: 1))
        XCTAssertEqual(model.isoTime, "1970-01-01T00:00:01.000+00:00")
        model.clearTime()
        model.mode = .table
        model.mode = .time
        XCTAssertEqual(model.isoTime, "")
        XCTAssertNil(model.timestampToCopy)
        XCTAssertNil(model.pickerDate)
    }

    func testCancelAndSwitchDoNotLeakInputAcrossEditors() async {
        let model = DeveloperToolbox()
        model.input = "[1,2]"
        let jsonEditor = model.editorBinding
        let pending = model.run(.format)
        model.cancelConversion()
        await pending.value
        XCTAssertTrue(pending.isCancelled)
        XCTAssertFalse(model.processing)
        XCTAssertEqual(model.input, "[1,2]")
        XCTAssertTrue(model.result.isEmpty)
        XCTAssertNil(model.error)
        model.mode = .url
        model.paste("100%")
        jsonEditor.wrappedValue = "late change"
        XCTAssertEqual(model.input, "100%")
        await model.run(.encode).value
        XCTAssertEqual(model.result, "100%25")
        model.paste(nil)
        XCTAssertEqual(model.input, "100%")
        XCTAssertNotNil(model.error)
        model.mode = .time
        model.input = "ignored"
        XCTAssertEqual(model.url, "100%")
        model.mode = .json
        jsonEditor.wrappedValue = "stale editor"
        XCTAssertEqual(model.input, "[1,2]")
    }

    func testExternalCancellationClearsProcessingAndAllowsRetry() async {
        let model = DeveloperToolbox()
        model.input = "[1, 2]"
        let work = model.run(.format)
        work.cancel()
        await work.value
        XCTAssertFalse(model.processing)
        XCTAssertNil(model.error)
        XCTAssertNil(model.status)
        XCTAssertTrue(model.result.isEmpty)
        XCTAssertEqual(model.input, "[1, 2]")
        await model.run(.minify).value
        XCTAssertEqual(model.result, "[1,2]")
    }

    func testCancelledConversionCannotClearOrOverwriteReplacement() async {
        let model = DeveloperToolbox()
        model.input = "[1]"
        let previous = model.run(.validate)
        model.input = "[2, 3]"
        let replacement = model.run(.minify)
        XCTAssertTrue(previous.isCancelled)
        await previous.value
        // The replacement may have finished before the awaiting test resumed.
        XCTAssertTrue(model.processing || model.result == "[2,3]")
        await replacement.value
        XCTAssertFalse(model.processing)
        XCTAssertFalse(replacement.isCancelled)
        XCTAssertNil(model.status)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.result, "[2,3]")
    }

    func testTimeModeIsNotOverwrittenByAnOldTextValidation() async {
        let model = DeveloperToolbox()
        model.input = "[1,2]"
        let prior = model.run(.validate)
        model.mode = .time
        model.timestamp = "-1"
        model.convertTime()
        await prior.value
        XCTAssertTrue(prior.isCancelled)
        XCTAssertFalse(model.processing)
        XCTAssertNil(model.status)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.timestampToCopy, "-1")
        model.mode = .json
        await model.run(.minify).value
        XCTAssertEqual(model.result, "[1,2]")
        model.input = String(repeating: "a", count: DeveloperToolbox.inputLimit + 1)
        XCTAssertEqual(model.input, "[1,2]")
        XCTAssertNotNil(model.error)
    }
}
