import AppKit
import XCTest
@testable import inchspace

@MainActor
final class ToolboxScheduleTests: XCTestCase {
    typealias Schedule = ToolboxSchedule
    typealias Zone = ToolboxSchedule.Zone

    private func zone(_ name: String) throws -> Zone {
        Zone(try XCTUnwrap(TimeZone(identifier: name)))
    }

    private func schedule(_ name: String, _ day: String, _ time: String) throws -> Schedule {
        let model = Schedule(now: Date(timeIntervalSince1970: 1_769_904_000), local: try zone(name).zone)
        model.day = day
        model.time = time
        return model
    }

    func testStrictWallClockAndDurationBounds() throws {
        let model = try schedule("Asia/Shanghai", "2000-02-29", "00:00")
        XCTAssertNotNil(model.notice)
        for day in ["1999-12-31", "2100-01-01", "2001-02-29", "2026-00-01", "2026-04-31", "2026-5-01", " 2026-05-01", "2026-05-01\n"] {
            model.day = day
            XCTAssertNil(model.notice, day)
            XCTAssertTrue(model.windows.isEmpty)
        }
        model.day = "2099-12-31"
        XCTAssertNotNil(model.notice)
        for time in ["9:00", "24:00", "10:60", "09:5", "09:50:00", "１２:００", " 11:00"] {
            model.time = time
            XCTAssertNil(model.notice, time)
        }
        model.time = "23:59"
        for minutes in ["", "0", "-1", "+60", "1.0", "10000", "1441", " 60", "６０"] {
            model.duration = minutes
            XCTAssertNil(model.notice, minutes)
        }
        for minutes in ["1", "1440"] {
            model.duration = minutes
            XCTAssertNotNil(model.notice)
            XCTAssertTrue(try XCTUnwrap(model.windows.first).end.contains("2100-01-01"))
        }
    }

    func testUSGapsAndFoldsRequireExplicitChoiceAndExpireOldCallbacks() throws {
        for (name, firstOffset, secondOffset) in [("America/Los_Angeles", "UTC-07:00", "UTC-08:00"),
                                                  ("America/New_York", "UTC-04:00", "UTC-05:00")] {
            let model = try schedule(name, "2026-03-08", "02:30")
            XCTAssertTrue(model.issue?.contains("跳过") == true)
            XCTAssertNil(model.notice)
            model.day = "2026-11-01"
            model.time = "01:30"
            XCTAssertNil(model.notice)
            XCTAssertTrue(model.windows.isEmpty)
            XCTAssertEqual(model.occurrences.map(\.offset), [firstOffset, secondOffset])
            let first = try XCTUnwrap(model.occurrences.first)
            let second = try XCTUnwrap(model.occurrences.last)
            XCTAssertEqual(second.id.timeIntervalSince(first.id), 3_600)
            let token = model.revision
            model.choose(first, revision: token)
            let window = try XCTUnwrap(model.windows.first)
            XCTAssertEqual(window.start, "2026-11-01 周日 01:30 \(firstOffset)")
            XCTAssertEqual(window.end, "2026-11-01 周日 01:30 \(secondOffset)")
            XCTAssertTrue(window.changesOffset)
            XCTAssertFalse(window.changesDay)
            model.choose(second, revision: model.revision)
            XCTAssertTrue(try XCTUnwrap(model.windows.first).end.contains("02:30 \(secondOffset)"))
            model.time = "01:31"
            model.time = "01:30"
            model.choose(first, revision: token)
            XCTAssertNil(model.selected)
            XCTAssertNil(model.notice)
            model.choose(first, revision: model.revision)
            model.duration = "45"
            XCTAssertNil(model.selected)
            XCTAssertNil(model.notice)
        }
    }

    func testLordHoweHalfHourFoldAndGapAndSkippedCalendarDay() throws {
        let model = try schedule("Australia/Lord_Howe", "2026-04-05", "01:45")
        XCTAssertEqual(model.occurrences.map(\.offset), ["UTC+11:00", "UTC+10:30"])
        let first = try XCTUnwrap(model.occurrences.first)
        XCTAssertEqual(try XCTUnwrap(model.occurrences.last).id.timeIntervalSince(first.id), 1800)
        model.choose(first, revision: model.revision)
        XCTAssertEqual(model.windows.first?.end, "2026-04-05 周日 02:15 UTC+10:30")
        model.day = "2026-10-04"
        model.time = "02:15"
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.occurrences.isEmpty)
        let apia = try schedule("Pacific/Apia", "2011-12-30", "12:00")
        XCTAssertTrue(apia.issue?.contains("跳过") == true)
    }

    func testTargetCrossesSpringTransitionEvenWhenSourceDoesNot() throws {
        let model = try schedule("UTC", "2026-03-08", "06:30")
        XCTAssertNil(model.notice)
        model.add(try zone("America/New_York"), revision: model.revision)
        let target = try XCTUnwrap(model.windows.last)
        XCTAssertEqual(target.start, "2026-03-08 周日 01:30 UTC-05:00")
        XCTAssertEqual(target.end, "2026-03-08 周日 03:30 UTC-04:00")
        XCTAssertTrue(target.changesOffset)
        XCTAssertFalse(target.changesDay)
        XCTAssertTrue(try XCTUnwrap(model.notice).contains("\(target.start) → \(target.end)"))
    }

    func testQuarterHourAndYearBoundaryWithExplicitWeekdays() throws {
        let model = try schedule("UTC", "2026-12-31", "09:30")
        model.add(try zone("Asia/Kathmandu"), revision: model.revision)
        model.add(try zone("Pacific/Kiritimati"), revision: model.revision)
        XCTAssertEqual(model.windows.count, 3)
        XCTAssertTrue(try XCTUnwrap(model.notice).contains("2026-12-31 周四 15:15 UTC+05:45"))
        let target = try XCTUnwrap(model.windows.last)
        XCTAssertEqual(target.start, "2026-12-31 周四 23:30 UTC+14:00")
        XCTAssertEqual(target.end, "2027-01-01 周五 00:30 UTC+14:00")
        XCTAssertTrue(target.changesDay)
        XCTAssertTrue(target.changesYear)
    }

    func testModernAndLegacyNamesAndChineseCitySearchShareAnIdentity() throws {
        let places = Schedule.Place.matching("")
        XCTAssertEqual(Set(places.map(\.id)).count, places.count)
        for (name, alias, city) in [("Asia/Kathmandu", "Katmandu", "加德满都"),
                                    ("Asia/Kolkata", "Calcutta", "加尔各答"),
                                    ("Europe/Kyiv", "Kiev", "基辅")] {
            let id = try zone(name).id
            for query in [name.lowercased(), alias, city] {
                XCTAssertTrue(Schedule.Place.matching(query).contains { $0.id == id }, query)
            }
            XCTAssertEqual(places.first { $0.id == id }?.zone.name, name)
        }
        XCTAssertEqual(Schedule.Place.matching("New York").first?.zone.name, "America/New_York")
        XCTAssertEqual(Schedule.Place.matching("UTC").first?.zone.id, Zone.utc.id)
        XCTAssertTrue(Schedule.Place.matching("not-a-city").isEmpty)
    }

    func testAliasDeduplicationLimitsAndSwitchingSourcePreservesLocalInput() throws {
        let model = try schedule("UTC", "2026-09-12", "15:47")
        let nepal = try zone("Asia/Kathmandu")
        let original = model.revision
        model.add(try zone("Etc/UTC"), revision: original)
        XCTAssertTrue(model.targets.isEmpty)
        model.add(nepal, revision: original)
        model.add(try zone("Asia/Katmandu"), revision: model.revision)
        model.add(try zone("Asia/Tokyo"), revision: original)
        model.remove(nepal, revision: original)
        XCTAssertEqual(model.targets.map(\.id), [nepal.id])
        model.setSource(nepal, revision: model.revision)
        XCTAssertEqual(model.day, "2026-09-12")
        XCTAssertEqual(model.time, "15:47")
        XCTAssertEqual(model.targets.map(\.id), [Zone.utc.id])
        model.remove(.utc, revision: model.revision)
        XCTAssertNil(model.notice)
        for name in ["America/Argentina/Buenos_Aires", "America/Argentina/Rio_Gallegos", "America/North_Dakota/New_Salem",
                     "America/Indiana/Indianapolis", "America/Argentina/Catamarca", "Asia/Shanghai"] {
            model.add(try zone(name), revision: model.revision)
        }
        XCTAssertEqual(model.targets.count, 5)
        XCTAssertEqual(model.windows.count, 6)
        XCTAssertTrue(try XCTUnwrap(model.notice).contains("America/Argentina/Catamarca"))
        XCTAssertFalse(try XCTUnwrap(model.notice).contains("Asia/Shanghai"))
    }

    func testInvalidOrStaleRequestsDoNotTouchClipboardAndFeedbackExpiresByID() throws {
        let model = try schedule("America/New_York", "2026-03-08", "01:30")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let old = model.revision
        model.copy(revision: old, to: board)
        XCTAssertEqual(board.string(forType: .string), try XCTUnwrap(model.notice))
        let first = try XCTUnwrap(model.feedback)
        XCTAssertTrue(first.success)
        model.copy(revision: old, to: board)
        model.clearFeedback(first.id)
        XCTAssertNotNil(model.feedback)
        let count = board.changeCount
        model.time = "02:30"
        XCTAssertNil(model.feedback)
        model.copy(revision: model.revision, to: board)
        model.time = "01:30"
        model.copy(revision: old, to: board)
        model.day = "2026-11-01"
        model.copy(revision: model.revision, to: board)
        model.day = "2026-11-03"
        model.remove(.utc, revision: model.revision)
        model.copy(revision: model.revision, to: board)
        model.add(.utc, revision: model.revision)
        let last = model.revision
        model.close()
        model.copy(revision: last, to: board)
        XCTAssertEqual(board.changeCount, count)
        XCTAssertNil(model.feedback)
    }
}
