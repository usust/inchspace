import Foundation
import IOKit.pwr_mgt
import XCTest
@testable import inchspace

@MainActor
final class TemporaryWakeTests: XCTestCase {
    private final class FakeClock {
        var now = ContinuousClock.now

        func advance(_ seconds: Int) {
            now += .seconds(seconds)
        }
    }

    private final class FakePower {
        var createStatus: IOReturn = kIOReturnSuccess
        var releaseStatus: IOReturn = kIOReturnSuccess
        var nextHandle: IOPMAssertionID = 100
        var createSeconds: [TimeInterval] = []
        var released: [IOPMAssertionID] = []

        func create(_ seconds: TimeInterval) -> (IOReturn, IOPMAssertionID) {
            createSeconds.append(seconds)
            guard createStatus == kIOReturnSuccess else {
                return (createStatus, IOPMAssertionID(kIOPMNullAssertionID))
            }
            let handle = nextHandle
            nextHandle += 1
            return (kIOReturnSuccess, handle)
        }

        func release(_ handle: IOPMAssertionID) -> IOReturn {
            released.append(handle)
            return releaseStatus
        }
    }

    private func makeWake(clock: FakeClock, power: FakePower) -> TemporaryWake {
        TemporaryWake(
            create: { power.create($0) },
            release: { power.release($0) },
            now: { clock.now },
            // Tests explicitly call checkDeadline after advancing the fake clock.
            // The injected wait still gets cancelled when a session ends.
            sleepUntil: { _ in }
        )
    }

    func testAcceptedDurationsPassExactSecondsAndRejectOtherValues() {
        for (minutes, seconds) in [(15, 900.0), (30, 1_800.0), (60, 3_600.0), (120, 7_200.0)] {
            let clock = FakeClock()
            let power = FakePower()
            let wake = makeWake(clock: clock, power: power)
            wake.start(minutes: minutes)
            XCTAssertEqual(power.createSeconds, [seconds])
            XCTAssertNotNil(wake.session)
            wake.stop(wake.session!.id)
        }

        let clock = FakeClock()
        let power = FakePower()
        let wake = makeWake(clock: clock, power: power)
        for invalid in [0, -1, 1, 14, 16, 121] { wake.start(minutes: invalid) }
        XCTAssertTrue(power.createSeconds.isEmpty)
        XCTAssertNil(wake.session)
    }

    func testCreateFailureDoesNotEnterRunningStateAndCanRetry() {
        let clock = FakeClock()
        let power = FakePower()
        power.createStatus = kIOReturnError
        let wake = makeWake(clock: clock, power: power)

        wake.start(minutes: 15)
        XCTAssertNil(wake.session)
        XCTAssertEqual(wake.failure, .start)

        power.createStatus = kIOReturnSuccess
        power.nextHandle = 0
        wake.start(minutes: 15)
        XCTAssertNil(wake.session)
        XCTAssertTrue(power.released.isEmpty)
        wake.start(minutes: 15)
        XCTAssertNotNil(wake.session)
        XCTAssertNil(wake.failure)
        wake.stop(wake.session!.id)
    }

    func testRepeatedStartAndStaleIdentifierCannotReplaceOrStopCurrentSession() {
        let clock = FakeClock()
        let power = FakePower()
        let wake = makeWake(clock: clock, power: power)

        wake.start(minutes: 15)
        let first = wake.session!
        wake.start(minutes: 120)
        XCTAssertEqual(power.createSeconds, [900])
        XCTAssertEqual(wake.session?.id, first.id)

        wake.stop(UUID())
        XCTAssertEqual(wake.session?.id, first.id)
        wake.stop(first.id)
        XCTAssertNil(wake.session)
    }

    func testReleaseFailureRetainsSessionAndRetrySucceeds() {
        let clock = FakeClock()
        let power = FakePower()
        let wake = makeWake(clock: clock, power: power)
        wake.start(minutes: 15)
        let id = wake.session!.id

        power.releaseStatus = kIOReturnError
        wake.stop(id)
        XCTAssertEqual(wake.session?.id, id)
        XCTAssertEqual(wake.failure, .stop)
        XCTAssertEqual(power.released.count, 1)

        power.releaseStatus = kIOReturnSuccess
        wake.stop(id)
        XCTAssertNil(wake.session)
        XCTAssertNil(wake.failure)
        XCTAssertEqual(power.released, [IOPMAssertionID(100), IOPMAssertionID(100)])
    }

    func testDeadlineUsesMonotonicClockAndSuccessfulExpiryClearsSession() {
        let clock = FakeClock()
        let power = FakePower()
        let wake = makeWake(clock: clock, power: power)
        wake.start(minutes: 15)
        let id = wake.session!.id

        clock.advance(899)
        wake.checkDeadline()
        XCTAssertEqual(wake.session?.id, id)
        clock.advance(1)
        wake.checkDeadline()
        XCTAssertNil(wake.session)
        XCTAssertEqual(power.released.count, 1)
    }

    func testExpiredReleaseFailureIsRetainedForExplicitRetry() {
        let clock = FakeClock()
        let power = FakePower()
        let wake = makeWake(clock: clock, power: power)
        wake.start(minutes: 15)
        let id = wake.session!.id
        clock.advance(900)
        power.releaseStatus = kIOReturnError
        wake.checkDeadline()
        XCTAssertEqual(wake.session?.id, id)
        XCTAssertEqual(wake.failure, .expired)

        wake.checkDeadline()
        wake.start(minutes: 60)
        XCTAssertEqual(power.released, [100])
        XCTAssertEqual(power.createSeconds, [900])

        power.releaseStatus = kIOReturnSuccess
        wake.stop(id)
        XCTAssertNil(wake.session)
        XCTAssertEqual(power.released, [100, 100])
    }

    func testTimerReleasesOnceAtDeadlineAfterAnEarlierReleaseFailed() async throws {
        let clock = FakeClock()
        let power = FakePower()
        var waits = [ContinuousClock.Instant]()
        let wake = TemporaryWake(create: power.create, release: power.release, now: { clock.now }) { deadline in
            waits.append(deadline)
            clock.now = deadline
        }
        wake.start(minutes: 60)
        let session = try XCTUnwrap(wake.session)
        power.releaseStatus = kIOReturnError
        wake.stop(session.id)
        XCTAssertEqual(wake.failure, .stop)
        power.releaseStatus = kIOReturnSuccess
        let timeout = ContinuousClock.now + .seconds(2)
        while wake.session != nil, ContinuousClock.now < timeout { await Task.yield() }
        XCTAssertEqual(waits, [session.deadline])
        XCTAssertNil(wake.session)
        wake.stop(session.id)
        wake.checkDeadline()
        XCTAssertEqual(power.released, [100, 100])
    }

    func testEndLabelMakesTomorrowExplicitAndEndDateFollowsRemainingDuration() throws {
        let clock = FakeClock()
        let power = FakePower()
        let wake = makeWake(clock: clock, power: power)
        wake.start(minutes: 15)
        let session = try XCTUnwrap(wake.session)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = ISO8601DateFormatter().date(from: "2024-01-01T23:50:00Z")!

        let end = wake.endDate(for: session, at: date)
        XCTAssertEqual(end.timeIntervalSince(date), 900, accuracy: 0.001)
        XCTAssertTrue(wake.endLabel(
            for: session,
            at: date,
            calendar: calendar,
            locale: Locale(identifier: "zh_CN")
        ).hasPrefix("明天 "))
        wake.stop(session.id)
    }

    func testEndLabelUsesInjectedTimeZoneForDayBoundaryAndTime() throws {
        let clock = FakeClock()
        let power = FakePower()
        let wake = makeWake(clock: clock, power: power)
        wake.start(minutes: 15)
        let session = try XCTUnwrap(wake.session)
        let date = ISO8601DateFormatter().date(from: "2024-01-01T23:50:00Z")!
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        var newYork = utc
        newYork.timeZone = TimeZone(identifier: "America/New_York")!

        let locale = Locale(identifier: "en_US")
        let utcLabel = wake.endLabel(for: session, at: date, calendar: utc, locale: locale)
        let newYorkLabel = wake.endLabel(for: session, at: date, calendar: newYork, locale: locale)
        XCTAssertTrue(utcLabel.hasPrefix("明天 "))
        XCTAssertFalse(newYorkLabel.hasPrefix("明天 "))
        for (calendar, label) in [(utc, utcLabel), (newYork, newYorkLabel)] {
            var style = Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)
            style.timeZone = calendar.timeZone
            XCTAssertTrue(label.hasSuffix(date.addingTimeInterval(900).formatted(style)), label)
        }
        wake.stop(session.id)
    }

    func testPrepareForTerminationReleasesCurrentSessionAndIsIdempotent() {
        let clock = FakeClock()
        let power = FakePower()
        let wake = makeWake(clock: clock, power: power)
        wake.start(minutes: 30)
        wake.prepareForTermination()
        wake.prepareForTermination()
        XCTAssertNil(wake.session)
        XCTAssertEqual(power.released.count, 1)
    }

    func testOldSessionCallbackCannotEndNewSession() async throws {
        let clock = FakeClock()
        let power = FakePower()
        var pending: [ContinuousClock.Instant: CheckedContinuation<Void, Never>] = [:]
        let wake = TemporaryWake(create: power.create, release: power.release, now: { clock.now }) { deadline in
            await withCheckedContinuation { pending[deadline] = $0 }
        }
        wake.start(minutes: 15)
        let first = try XCTUnwrap(wake.session)
        let timeout = ContinuousClock.now + .seconds(2)
        while pending[first.deadline] == nil, ContinuousClock.now < timeout { await Task.yield() }
        wake.stop(first.id)
        power.nextHandle = 100
        wake.start(minutes: 30)
        let second = try XCTUnwrap(wake.session)
        while pending[second.deadline] == nil, ContinuousClock.now < timeout { await Task.yield() }
        // Deliver the cancelled wait after a new session reused the IOKit handle.
        clock.now = second.deadline
        let stale = try XCTUnwrap(pending.removeValue(forKey: first.deadline))
        stale.resume()
        await Task.yield()
        wake.stop(first.id)
        XCTAssertEqual(wake.session?.id, second.id)
        XCTAssertEqual(power.released, [100])
        let current = try XCTUnwrap(pending.removeValue(forKey: second.deadline))
        current.resume()
        while wake.session != nil, ContinuousClock.now < timeout { await Task.yield() }
        XCTAssertNil(wake.session)
        XCTAssertEqual(power.released, [100, 100])
    }
}
