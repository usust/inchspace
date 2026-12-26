import XCTest
@testable import inchspace

nonisolated final class NetworkHealthAnalyzerTests: XCTestCase {
    private let target = NetworkTarget(group: .external, name: "Private service", address: "https://example.invalid/secret")
    private let timeout = NetworkMeasurement(failure: .timeout)
    private let slow = NetworkMeasurement(milliseconds: 1200)
    private let normal = NetworkMeasurement(milliseconds: 30)

    private func date(_ second: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(second)) }

    private func establishBaseline(_ analyzer: inout NetworkHealthAnalyzer, for target: NetworkTarget,
                                   milliseconds: Double = 30) {
        for time in -5 ... -1 {
            XCTAssertNil(analyzer.record(.init(milliseconds: milliseconds), for: target, at: date(time), automatic: true))
            XCTAssertEqual(analyzer.status(for: target.id), .normal)
        }
    }

    func testManualChecksShowResultsWithoutStartingAutomaticVerificationOrAlerts() {
        var analyzer = NetworkHealthAnalyzer()
        for (index, result) in [timeout, timeout, timeout, slow, normal].enumerated() {
            XCTAssertNil(analyzer.record(result, for: target, at: date(index), automatic: false))
            XCTAssertFalse(analyzer.needsReview(target.id))
            XCTAssertEqual(analyzer.status(for: target.id), [.failed, .failed, .failed, .normal, .normal][index])
        }
        XCTAssertEqual(analyzer.samples(for: target.id).count, 5)
        XCTAssertEqual(analyzer.lastSuccess(for: target.id), date(4))
        XCTAssertTrue(analyzer.events.isEmpty)
        XCTAssertTrue(analyzer.notices(for: [target]).isEmpty)
    }

    func testInterleavedSlowAndFailedChecksNeverShareAStreakAndReturnToAverageIsNormal() {
        var analyzer = NetworkHealthAnalyzer()
        establishBaseline(&analyzer, for: target)
        for (index, result) in [timeout, timeout, slow, slow, timeout, timeout].enumerated() {
            XCTAssertNil(analyzer.record(result, for: target, at: date(index), automatic: true))
            XCTAssertTrue(analyzer.needsReview(target.id))
            XCTAssertTrue(analyzer.events.isEmpty)
        }
        XCTAssertNil(analyzer.record(normal, for: target, at: date(6), automatic: true))
        XCTAssertEqual(analyzer.status(for: target.id), .normal)
        XCTAssertTrue(analyzer.notices(for: [target]).isEmpty)
    }

    func testRecentAverageTracksOnlyTheLastTwentyNormalResponses() {
        var analyzer = NetworkHealthAnalyzer()
        for time in 0..<25 {
            _ = analyzer.record(.init(milliseconds: Double(100 + time)), for: target, at: date(time), automatic: true)
            if time < 4 { XCTAssertNil(analyzer.recentAverage(for: target.id)) }
            if time == 4 { XCTAssertEqual(analyzer.recentAverage(for: target.id), 102) }
        }
        XCTAssertEqual(analyzer.recentAverage(for: target.id), 114.5)
        for (offset, result) in [slow, timeout, NetworkMeasurement(failure: .permission)].enumerated() {
            _ = analyzer.record(result, for: target, at: date(25 + offset), automatic: true)
            XCTAssertEqual(analyzer.recentAverage(for: target.id), 114.5)
        }
    }

    func testUsualVariationDoesNotTriggerReviewAndReturningToItsUpperEndResolvesASpike() throws {
        var analyzer = NetworkHealthAnalyzer()
        let normalRange = [1000.0, 1100, 1200, 1800, 1900, 2000]
        for (time, ms) in normalRange.enumerated() {
            _ = analyzer.record(.init(milliseconds: ms), for: target, at: date(time), automatic: true)
            XCTAssertEqual(analyzer.status(for: target.id), .normal)
        }
        XCTAssertEqual(analyzer.recentAverage(for: target.id), 1500)
        // A target with a wide spread can exceed 1.5x the mean without being exceptional.
        _ = analyzer.record(.init(milliseconds: 2300), for: target, at: date(6), automatic: true)
        XCTAssertFalse(analyzer.needsReview(target.id))
        for time in 7...9 { _ = analyzer.record(.init(milliseconds: 3000), for: target, at: date(time), automatic: true) }
        let issue = try XCTUnwrap(analyzer.notices(for: [target]).first)
        XCTAssertTrue(issue.slow)
        XCTAssertNil(analyzer.record(.init(milliseconds: 2000), for: target, at: date(10), automatic: true))
        XCTAssertEqual(analyzer.record(.init(milliseconds: 2000), for: target, at: date(11), automatic: true)?.id, issue.id)
    }

    func testSmallPingVariationsStayQuietWhileSustainedRelativeSpikesAreDetected() {
        for method in [NetworkMethod.ping, .gateway] {
            let device = NetworkTarget(group: .lan, method: method)
            var analyzer = NetworkHealthAnalyzer()
            establishBaseline(&analyzer, for: device, milliseconds: 0.5)
            for time in 0...2 {
                _ = analyzer.record(.init(milliseconds: 1), for: device, at: date(time), automatic: true)
                XCTAssertFalse(analyzer.needsReview(device.id))
            }
            for time in 3...5 { _ = analyzer.record(.init(milliseconds: 10), for: device, at: date(time), automatic: true) }
            XCTAssertEqual(analyzer.status(for: device.id), .slow)
            XCTAssertEqual(analyzer.events.count, 1)
        }
    }

    func testSteadySlowServiceIgnoresAnIsolatedSpikeButStillDetectsTimeouts() throws {
        var analyzer = NetworkHealthAnalyzer()
        let steady = NetworkMeasurement(milliseconds: 1800)
        for time in 0..<70 {
            XCTAssertNil(analyzer.record(steady, for: target, at: date(time), automatic: true))
            XCTAssertFalse(analyzer.needsReview(target.id))
        }
        XCTAssertNil(analyzer.record(.init(milliseconds: 3800), for: target, at: date(70), automatic: true))
        XCTAssertTrue(analyzer.needsReview(target.id))
        XCTAssertNil(analyzer.record(steady, for: target, at: date(71), automatic: true))
        XCTAssertEqual(analyzer.status(for: target.id), .normal)
        XCTAssertTrue(analyzer.events.isEmpty)

        for time in 72...74 { XCTAssertNil(analyzer.record(timeout, for: target, at: date(time), automatic: true)) }
        let issue = try XCTUnwrap(analyzer.notices(for: [target]).first)
        XCTAssertFalse(issue.slow)
        XCTAssertTrue(issue.detail.contains("请求超时"))
        XCTAssertNil(analyzer.record(steady, for: target, at: date(75), automatic: true))
        XCTAssertEqual(analyzer.record(steady, for: target, at: date(76), automatic: true)?.id, issue.id)
        XCTAssertEqual(analyzer.status(for: target.id), .normal)
    }

    func testSustainedSpikeDoesNotReplaceBaselineOrRecoverAtTheAlertBoundary() throws {
        var analyzer = NetworkHealthAnalyzer()
        establishBaseline(&analyzer, for: target, milliseconds: 2000)
        for time in 0..<65 {
            XCTAssertNil(analyzer.record(.init(milliseconds: 3000), for: target, at: date(time), automatic: true))
        }
        let issue = try XCTUnwrap(analyzer.notices(for: [target]).first)
        XCTAssertTrue(issue.slow)
        XCTAssertTrue(issue.detail.contains("2000 ms"))
        XCTAssertEqual(analyzer.events.count, 1)
        XCTAssertEqual(analyzer.events.first?.start, date(0))
        for time in 65...67 {
            XCTAssertNil(analyzer.record(.init(milliseconds: 2950), for: target, at: date(time), automatic: true))
            XCTAssertEqual(analyzer.status(for: target.id), .slow)
        }
        XCTAssertNil(analyzer.record(.init(milliseconds: 2000), for: target, at: date(68), automatic: true))
        XCTAssertEqual(analyzer.record(slow, for: target, at: date(69), automatic: true)?.id, issue.id)
    }

    func testAutomaticBaselineIsPerTargetAndDoesNotReuseManualOrPreSleepSamples() {
        var analyzer = NetworkHealthAnalyzer()
        let peer = NetworkTarget(group: .external)
        establishBaseline(&analyzer, for: peer)
        for time in -5 ... -1 { _ = analyzer.record(normal, for: target, at: date(time), automatic: false) }
        for time in 0...4 {
            for item in [target, peer] { _ = analyzer.record(slow, for: item, at: date(time), automatic: true) }
        }
        XCTAssertEqual(analyzer.status(for: target.id), .normal)
        XCTAssertEqual(analyzer.status(for: peer.id), .slow)
        XCTAssertEqual(analyzer.events.map(\.targetID), [peer.id])
        XCTAssertEqual(analyzer.recentAverage(for: target.id), 1200)
        analyzer.interrupt(at: date(5), keepSamples: true)
        XCTAssertNil(analyzer.recentAverage(for: target.id))
        for time in 6...10 {
            _ = analyzer.record(.init(milliseconds: 3500), for: target, at: date(time), automatic: true)
            XCTAssertEqual(analyzer.status(for: target.id), .normal)
        }
        XCTAssertEqual(analyzer.samples(for: target.id).count, 15)
        XCTAssertEqual(analyzer.events.count, 1)
    }

    func testFailureStartsAtFirstSampleAndRequiresTwoSuccessesInARowToRecover() throws {
        var analyzer = NetworkHealthAnalyzer()
        for time in [0, 5, 10, 40] {
            XCTAssertNil(analyzer.record(timeout, for: target, at: date(time), automatic: true))
            XCTAssertEqual(analyzer.needsReview(target.id), time < 10)
        }
        XCTAssertEqual(analyzer.status(for: target.id), .failed)
        let issue = try XCTUnwrap(analyzer.notices(for: [target]).first)
        XCTAssertEqual(issue.targetID, target.id)
        XCTAssertFalse(issue.offline)
        XCTAssertTrue(issue.detail.contains("连续 3 次请求超时"))
        XCTAssertEqual(analyzer.events.first?.start, date(0))
        XCTAssertEqual(analyzer.events.first?.duration(at: date(45)), 45)
        for (time, result) in [(50, normal), (55, timeout), (60, normal)] {
            XCTAssertNil(analyzer.record(result, for: target, at: date(time), automatic: true))
            XCTAssertTrue(analyzer.needsReview(target.id))
            XCTAssertEqual(analyzer.notices(for: [target]).first?.id, issue.id)
        }
        let restored = try XCTUnwrap(analyzer.record(normal, for: target, at: date(65), automatic: true))
        XCTAssertEqual(restored.id, issue.id)
        XCTAssertTrue(restored.detail.contains("1 分 5 秒"))
        XCTAssertTrue(restored.detail.contains("30 ms"))
        XCTAssertNil(analyzer.record(normal, for: target, at: date(95), automatic: true))
        XCTAssertEqual(analyzer.events.count, 1)
        XCTAssertTrue(try XCTUnwrap(analyzer.events.first).resolved)
        XCTAssertEqual(analyzer.events.first?.duration(at: date(95)), 65)
        XCTAssertTrue(analyzer.notices(for: [target]).isEmpty)
    }

    func testSlowHTTPErrorCountsAsFailureAndKeepsItsTimingOutOfTheAverage() throws {
        var analyzer = NetworkHealthAnalyzer()
        establishBaseline(&analyzer, for: target)
        for (index, failure) in [NetworkFailure.dns, .tls, .http(503)].enumerated() {
            let result = NetworkMeasurement(milliseconds: index == 2 ? 2400 : nil, failure: failure)
            XCTAssertNil(analyzer.record(result, for: target, at: date(index), automatic: true))
        }
        let last = try XCTUnwrap(analyzer.samples(for: target.id).last)
        XCTAssertEqual(last.milliseconds, 2400)
        XCTAssertFalse(last.success)
        XCTAssertEqual(analyzer.lastSuccess(for: target.id), date(-1))
        let issue = try XCTUnwrap(analyzer.notices(for: [target]).first)
        XCTAssertFalse(issue.slow)
        XCTAssertFalse(issue.offline)
        XCTAssertTrue(issue.detail.contains("最近一次"))
        XCTAssertTrue(issue.detail.contains("HTTP 503"))
        for text in [issue.title, issue.detail] {
            XCTAssertFalse(text.contains(target.name))
            XCTAssertFalse(text.contains("example.invalid"))
            XCTAssertFalse(text.contains("secret"))
        }
        for time in 3...5 { XCTAssertNil(analyzer.record(slow, for: target, at: date(time), automatic: true)) }
        let changed = try XCTUnwrap(analyzer.notices(for: [target]).first)
        XCTAssertEqual(changed.id, issue.id)
        XCTAssertTrue(changed.slow)
        XCTAssertTrue(changed.title.contains("响应仍慢"))
        XCTAssertTrue(changed.detail.contains("近期平均 30 ms"))
        XCTAssertTrue(changed.detail.contains("1200 ms"))
        XCTAssertEqual(analyzer.events.count, 1)
        XCTAssertNil(analyzer.events.first?.end)
    }

    func testGatewayHasToAnswerOnThisNetworkBeforeSilenceIsAFailure() throws {
        var analyzer = NetworkHealthAnalyzer()
        let gateway = NetworkTarget(group: .lan, method: .gateway)
        for time in 0...3 {
            XCTAssertNil(analyzer.record(timeout, for: gateway, at: date(time), automatic: true))
            XCTAssertEqual(analyzer.status(for: gateway.id), .unknown)
            XCTAssertFalse(analyzer.needsReview(gateway.id))
            XCTAssertEqual(analyzer.samples(for: gateway.id).last?.failure, .gatewaySilent)
        }
        XCTAssertNil(analyzer.record(normal, for: gateway, at: date(4), automatic: true))
        for time in 5...7 { XCTAssertNil(analyzer.record(timeout, for: gateway, at: date(time), automatic: true)) }
        let issue = try XCTUnwrap(analyzer.notices(for: [gateway]).first)
        XCTAssertTrue(issue.title.contains("网关未响应"))
        XCTAssertFalse(issue.offline)
        analyzer.interrupt(at: date(8), keepSamples: true)
        XCTAssertNil(analyzer.record(timeout, for: gateway, at: date(9), automatic: true))
        XCTAssertEqual(analyzer.status(for: gateway.id), .unknown)
        XCTAssertNil(analyzer.lastSuccess(for: gateway.id))
        XCTAssertEqual(analyzer.samples(for: gateway.id).count, 9)
    }

    func testInconclusiveResultBreaksTheStreakAndStopsAnIncidentWithoutFalseRecovery() {
        var analyzer = NetworkHealthAnalyzer()
        for (index, result) in [timeout, timeout, .init(failure: .unavailable), timeout, timeout].enumerated() {
            XCTAssertNil(analyzer.record(result, for: target, at: date(index), automatic: true))
            XCTAssertTrue(analyzer.events.isEmpty)
        }
        XCTAssertNil(analyzer.record(timeout, for: target, at: date(5), automatic: true))
        XCTAssertEqual(analyzer.events.first?.start, date(3))
        XCTAssertNil(analyzer.record(.init(failure: .permission), for: target, at: date(6), automatic: true))
        XCTAssertEqual(analyzer.status(for: target.id), .unknown)
        XCTAssertEqual(analyzer.events.first?.end, date(6))
        XCTAssertEqual(analyzer.events.first?.resolved, false)
        XCTAssertTrue(analyzer.notices(for: [target]).isEmpty)
        for time in 7...8 { XCTAssertNil(analyzer.record(normal, for: target, at: date(time), automatic: true)) }
    }

    func testTargetAlertOptOutKeepsItsOwnSamplesAndEventsIndependent() {
        var analyzer = NetworkHealthAnalyzer()
        let muted = NetworkTarget(group: .internet, alerts: false)
        establishBaseline(&analyzer, for: muted)
        for time in 0...2 {
            XCTAssertNil(analyzer.record(slow, for: muted, at: date(time), automatic: true))
            XCTAssertNil(analyzer.record(normal, for: target, at: date(time), automatic: true))
        }
        XCTAssertEqual(analyzer.status(for: muted.id), .slow)
        XCTAssertEqual(analyzer.status(for: target.id), .normal)
        XCTAssertEqual(analyzer.events.first?.targetID, muted.id)
        XCTAssertTrue(analyzer.notices(for: [target, muted]).isEmpty)
        for time in 3...4 { XCTAssertNil(analyzer.record(normal, for: muted, at: date(time), automatic: true)) }
        XCTAssertEqual(analyzer.events.first?.resolved, true)
    }

    func testGroupStatusUsesOnlyConfirmedFailuresForFailureAndPartialStates() {
        let cases: [([NetworkHealthStatus], NetworkHealthStatus)] = [
            ([], .unconfigured), ([.paused, .paused], .paused), ([.unknown, .unknown], .unknown),
            ([.unknown, .normal], .normal), ([.unknown, .failed], .partial),
            ([.unknown, .normal, .failed], .partial), ([.unknown, .recovering], .recovering),
            ([.normal, .normal], .normal), ([.normal, .checking], .checking),
            ([.normal, .recovering], .recovering), ([.normal, .slow], .slow),
            ([.failed, .normal], .partial), ([.slow, .failed], .partial), ([.failed, .failed], .failed)
        ]
        for (states, expected) in cases {
            XCTAssertEqual(NetworkHealthAnalyzer.groupStatus(states), expected)
            XCTAssertEqual(NetworkHealthAnalyzer.groupStatus(states.reversed()), expected)
        }
    }

    func testPathInterruptionSuppressesDownstreamFailuresAndSleepEndsObservationsWithoutRecovery() throws {
        var analyzer = NetworkHealthAnalyzer()
        for time in 0...2 { XCTAssertNil(analyzer.record(timeout, for: target, at: date(time), automatic: true)) }
        XCTAssertNil(analyzer.confirmPath(connected: false, since: date(10), at: date(15)))
        XCTAssertNil(analyzer.confirmPath(connected: false, since: date(20), at: date(25)))
        let notices = analyzer.notices(for: [target])
        XCTAssertEqual(notices.count, 1)
        let offline = try XCTUnwrap(notices.first)
        XCTAssertTrue(offline.offline)
        XCTAssertNil(offline.targetID)
        analyzer.interrupt(at: date(30), keepOffline: true)
        XCTAssertEqual(analyzer.events.count, 2)
        XCTAssertNil(analyzer.events.first?.end)
        XCTAssertEqual(analyzer.events.last?.end, date(30))
        XCTAssertEqual(analyzer.events.last?.resolved, false)
        XCTAssertTrue(analyzer.samples(for: target.id).isEmpty)
        let recovery = try XCTUnwrap(analyzer.confirmPath(connected: true, since: date(30), at: date(35)))
        XCTAssertEqual(offline.id, recovery.id)
        XCTAssertTrue(recovery.title.contains("路径"))
        XCTAssertTrue(recovery.detail.contains("正在复核"))
        XCTAssertTrue(recovery.detail.contains("25 秒"))
        XCTAssertNil(analyzer.confirmPath(connected: true, since: date(30), at: date(36)))
        XCTAssertNil(analyzer.confirmPath(connected: false, since: date(40), at: date(45)))
        analyzer.interrupt(at: date(50))
        XCTAssertNil(analyzer.confirmPath(connected: true, since: date(1000), at: date(1005)))
        XCTAssertEqual(analyzer.events.first?.resolved, false)
        XCTAssertEqual(analyzer.events.first?.duration(at: date(1005)), 10)
        XCTAssertTrue(analyzer.notices(for: [target]).isEmpty)
    }

    func testBoundedHistoryAndClearingDoNotReopenAnActiveIssue() throws {
        var analyzer = NetworkHealthAnalyzer()
        establishBaseline(&analyzer, for: target)
        for index in 0..<51 {
            for offset in 0...2 { _ = analyzer.record(slow, for: target, at: date(index * 5 + offset), automatic: true) }
            for offset in 3...4 { _ = analyzer.record(normal, for: target, at: date(index * 5 + offset), automatic: true) }
        }
        XCTAssertEqual(analyzer.events.count, 50)
        XCTAssertEqual(analyzer.events.first?.start, date(250))
        XCTAssertEqual(analyzer.events.last?.start, date(5))
        XCTAssertEqual(analyzer.samples(for: target.id).count, 60)
        XCTAssertEqual(analyzer.samples(for: target.id).first?.date, date(195))
        for time in 255...257 { _ = analyzer.record(timeout, for: target, at: date(time), automatic: true) }
        let id = try XCTUnwrap(analyzer.notices(for: [target]).first?.id)
        analyzer.clearEvents()
        XCTAssertNil(analyzer.record(timeout, for: target, at: date(258), automatic: true))
        XCTAssertEqual(analyzer.notices(for: [target]).first?.id, id)
        XCTAssertNil(analyzer.record(normal, for: target, at: date(259), automatic: true))
        XCTAssertEqual(analyzer.record(normal, for: target, at: date(260), automatic: true)?.id, id)
        XCTAssertTrue(analyzer.events.isEmpty)
    }
}
