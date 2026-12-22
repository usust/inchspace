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
