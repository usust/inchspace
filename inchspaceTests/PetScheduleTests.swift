import XCTest
@testable import inchspace

nonisolated final class PetScheduleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func meeting(_ offset: TimeInterval) -> PetScheduledItem {
        PetScheduledItem(id: .init(identifier: "weekly", date: now.addingTimeInterval(offset)),
                         title: "项目会", eventEnd: now.addingTimeInterval(offset + 3600))
    }

    private func reminder(_ offset: TimeInterval) -> PetScheduledItem {
        PetScheduledItem(id: .init(identifier: "recurring", date: now.addingTimeInterval(offset)),
                         title: "缴费", canComplete: true)
    }

    func testMeetingFiresOnceExactlyFiveMinutesEarlyAndTracksRescheduling() {
        var window = PetScheduleWindow()
        let event = meeting(310)
        XCTAssertTrue(window.update([event], now: now).isEmpty)
        XCTAssertEqual(window.delay(at: now), 10)
        XCTAssertEqual(window.update([event, event], now: now.addingTimeInterval(10)), [event])
        XCTAssertTrue(window.update([event], now: now.addingTimeInterval(11)).isEmpty)
        let moved = meeting(330)
        XCTAssertEqual(window.update([moved], now: now.addingTimeInterval(30)), [moved])
        XCTAssertNil(window.active[event.id])
        XCTAssertTrue(window.update([], now: now.addingTimeInterval(32)).isEmpty)
        XCTAssertNil(window.active[moved.id])
    }

    func testReminderDueTimeRejectsOldBacklogAndCatchesSleep() {
        var window = PetScheduleWindow()
        let recent = reminder(-15), old = reminder(-3600), next = reminder(10)
        XCTAssertEqual(window.update([old, next, recent], now: now), [recent])
        XCTAssertEqual(window.delay(at: now), 10)
        XCTAssertEqual(window.update([old, next, recent], now: now.addingTimeInterval(900)), [next])
        XCTAssertTrue(window.update([old, next, recent], now: now.addingTimeInterval(930)).isEmpty)
        XCTAssertTrue(window.update([], now: now.addingTimeInterval(960)).isEmpty)
        XCTAssertNil(window.active[next.id])
    }

    func testDateOnlyUsesMorningAndTimedReminderRespectsExplicitTimeZone() throws {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        var date = DateComponents(year: 2026, month: 12, day: 8)
        let localNine = try XCTUnwrap(PetScheduledItem.dueDate(date, localTimeZone: east))
        date.timeZone = utc
        date.hour = 1
        date.minute = 0
        XCTAssertEqual(PetScheduledItem.dueDate(date, localTimeZone: east), localNine)
        date.hour = 0
        XCTAssertEqual(PetScheduledItem.dueDate(date, localTimeZone: east), localNine.addingTimeInterval(-3600))
        XCTAssertNil(PetScheduledItem.dueDate(DateComponents(hour: 5), localTimeZone: utc))
    }

    func testMeetingLinkPrefersKnownHTTPSConferenceProviders() {
        let join = URL(string: "https://us02web.zoom.us/j/1234?pwd=example")
        XCTAssertEqual(PetScheduledItem.meetingLink(url: join, location: "https://meeting.tencent.com/dm/abc", notes: nil), join)
        let notes = "文档 https://example.org/docs\n加入会议 https://meet.google.com/abc-defg-hij"
        XCTAssertEqual(PetScheduledItem.meetingLink(url: nil, location: "会议室", notes: notes)?.absoluteString,
                       "https://meet.google.com/abc-defg-hij")
        for unsafe in ["http://zoom.us/j/1", "https://evilzoom.us/j/1", "https://zoom.us.evil.com/j/1",
                       "https://user@zoom.us/j/1", "file:///tmp/meeting", "https://meet.google.com/"] {
            XCTAssertNil(PetScheduledItem.meetingLink(url: URL(string: unsafe), location: nil, notes: nil), unsafe)
        }
    }
}
