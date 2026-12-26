import XCTest
@testable import inchspace

@MainActor
final class NetworkHealthStoreTests: XCTestCase {
    /// Each call advances to a scheduled wakeup. No real network, sleep or workspace notifications.
    @MainActor private final class Clock {
        var now = Date(timeIntervalSince1970: 1_000)
        var waits: [UUID: (TimeInterval, AsyncStream<Void>.Continuation)] = [:]

        func sleep(_ seconds: TimeInterval) async throws {
            let id = UUID()
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            waits[id] = (seconds, continuation)
            defer { waits[id] = nil }
            for await _ in stream { break }
            try Task.checkCancellation()
        }

        func advance(_ expected: TimeInterval, file: StaticString = #filePath, line: UInt = #line) throws {
            let (delay, continuation) = try XCTUnwrap(waits.values.first, file: file, line: line)
            XCTAssertEqual(waits.count, 1, file: file, line: line)
            XCTAssertEqual(delay, expected, file: file, line: line)
            waits.removeAll()
            now.addTimeInterval(delay)
            continuation.finish()
        }
    }

    @MainActor private final class Responses {
        var calls: [NetworkTarget] = []
        var values: [UUID: [NetworkMeasurement]] = [:]
        var blocked = Set<String>()
        var outstanding: [String: CheckedContinuation<NetworkMeasurement, Never>] = [:]
        var completed = 0

        func measure(_ target: NetworkTarget) async -> NetworkMeasurement {
            calls.append(target)
            defer { completed += 1 }
            if blocked.contains(target.address) {
                return await withCheckedContinuation { outstanding[target.address] = $0 }
            }
            if values[target.id]?.isEmpty == false { return values[target.id]!.removeFirst() }
            return .init(milliseconds: 24)
        }
    }

    private let wifi = NetworkHealthPath(connected: true, interface: "Wi-Fi", gateway: "10.0.0.1", device: "en0")
    private let wired = NetworkHealthPath(connected: true, interface: "以太网", gateway: "10.1.0.1", device: "en1")
    private let site = NetworkTarget(group: .external, name: "服务", address: "https://one.invalid/health")
    private let local = NetworkTarget(group: .lan, name: "内网", method: .ping, address: "10.0.0.2")
    private let timeout = NetworkMeasurement(failure: .timeout)
    private let clock = Clock()
    private let responses = Responses()

    private func preferences() throws -> UserDefaults {
        let name = "NetworkHealthStoreTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func make(_ defaults: UserDefaults, sink: PetAlertSink? = nil) -> NetworkHealthStore {
        NetworkHealthStore(defaults: defaults, sink: sink, probe: { [responses] target, _ in
            await responses.measure(target)
        }, now: { [clock] in clock.now }, sleep: clock.sleep)
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        try Task.checkCancellation()
        XCTAssertTrue(condition(), "Timed out waiting for the test scheduler", file: file, line: line)
    }

    private func next(_ seconds: TimeInterval, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await until({ self.clock.waits.count == 1 }, file: file, line: line)
        try clock.advance(seconds, file: file, line: line)
    }

    func testPassivePageAndPetCannotStartChecksAndManualRequestsDoNotRepeat() async throws {
        let defaults = try preferences()
        let sink = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        let store = make(defaults, sink: sink)
        defer { store.stop(); sink.setPetVisible(false) }
        store.setPageVisible(true)
        store.updatePath(wifi)
        sink.setEnabled(.networkHealth, true)
        sink.setPetVisible(true)
        store.save(.init(targets: [site, local]))
        XCTAssertFalse(store.automatic)
        XCTAssertTrue(responses.calls.isEmpty)
        responses.values[site.id] = [timeout, timeout, timeout]
        for count in 1...3 {
            store.checkNow()
            store.checkNow()
            try await until { !store.running }
            XCTAssertEqual(responses.calls.count, count * 2)
            XCTAssertTrue(clock.waits.isEmpty)
        }
        XCTAssertEqual(store.status(for: .external), .failed)
        XCTAssertEqual(store.status(for: .lan), .normal)
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertNil(sink.notice)
    }

    func testUnknownGatewayDoesNotHideThreeLANRepliesOrSubsequentFailures() async throws {
        let store = make(try preferences())
        defer { store.stop() }
        let gateway = NetworkTarget(group: .lan, name: "默认网关", method: .gateway)
        let devices = (2...4).map {
            NetworkTarget(group: .lan, name: "设备 \($0)", method: .ping, address: "10.0.0.\($0)")
        }
        store.save(.init(targets: [gateway] + devices))
        store.updatePath(wifi)
        responses.values[gateway.id] = [.init(failure: .noGateway), timeout, timeout, .init(milliseconds: 3), timeout]
        for failure in [NetworkFailure.noGateway, .gatewaySilent] {
            store.checkNow()
            try await until { !store.running }
            XCTAssertEqual(store.samples(for: gateway.id).last?.failure, failure)
            XCTAssertEqual(store.status(for: gateway.id), .unknown)
            XCTAssertEqual(store.status(for: .lan), .normal)
            XCTAssertEqual(store.overviewTarget(in: store.enabledTargets), devices.first)
            XCTAssertTrue(store.summary.contains("1 个待确认"))
        }
        responses.values[devices[1].id] = [timeout]
        store.checkNow()
        try await until { !store.running }
        XCTAssertEqual(store.status(for: .lan), .partial)

        store.checkNow()
        try await until { !store.running }
        XCTAssertEqual(store.overviewTarget(in: store.enabledTargets), gateway)
        XCTAssertEqual(store.status(for: .lan), .normal)
        store.checkNow()
        try await until { !store.running }
        XCTAssertEqual(store.status(for: gateway.id), .failed)
        XCTAssertEqual(store.status(for: .lan), .partial)
        XCTAssertEqual(store.overviewTarget(in: store.enabledTargets), gateway)
    }

    func testAllInconclusiveLANResultsStayUnknownAndDoNotTriggerReviews() async throws {
        let store = make(try preferences())
        defer { store.stop() }
        let gateway = NetworkTarget(group: .lan, name: "默认网关", method: .gateway)
        store.save(.init(targets: [gateway, local]))
        store.updatePath(wifi)
        responses.values[gateway.id] = [timeout, timeout]
        responses.values[local.id] = [.init(failure: .permission)]
        store.setAutomatic(true)
        try await until { !store.running }
        XCTAssertEqual(store.status(for: .lan), .unknown)
        XCTAssertEqual(store.overviewTarget(in: store.enabledTargets), gateway)
        XCTAssertFalse(store.reviewPending)
        try await next(30)
        try await until { store.samples(for: self.local.id).count == 2 }
        XCTAssertEqual(store.status(for: .lan), .normal)
        XCTAssertEqual(store.overviewTarget(in: store.enabledTargets), local)
        XCTAssertTrue(store.events.isEmpty)
    }

    func testOnlyFailingTargetIsRetriedAndRecoveryIsSentOnceAfterTwoGoodSamples() async throws {
        let defaults = try preferences()
        let sink = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        let store = make(defaults, sink: sink)
        defer { store.stop(); sink.setPetVisible(false) }
        sink.setEnabled(.networkHealth, true)
        sink.setPetVisible(true)
        store.updatePath(wifi)
        store.save(.init(targets: [local, site]))
        responses.values[site.id] = Array(repeating: timeout, count: 4)
        store.setAutomatic(true)
        store.setAutomatic(true)
        store.setPageVisible(false)
        try await until { store.reviewPending }
        store.checkNow()
        store.checkNow()
        XCTAssertFalse(store.running)
        XCTAssertEqual(responses.calls.count, 2)
        try await next(5)
        try await until { store.samples(for: self.site.id).count == 2 }
        XCTAssertNil(sink.notice)
        XCTAssertEqual(store.status(for: .external), .recovering)
        try await next(5)
        try await until { sink.notice != nil }
        XCTAssertEqual(store.events.count, 1)
        XCTAssertEqual(store.samples(for: local.id).count, 1)
        XCTAssertEqual(store.samples(for: site.id).count, 3)
        XCTAssertEqual(store.status(for: .external), .failed)
        XCTAssertTrue(store.summary.contains("内网正常"))
        let alert = try XCTUnwrap(sink.notice)
        XCTAssertTrue(alert.detail.contains("内网正常"))
        XCTAssertTrue(alert.detail.contains("连续 3 次请求超时"))
        alert.onDisplay?()
        sink.respond(to: alert.id)
        try await next(20)
        try await until { store.samples(for: self.site.id).count == 4 }
        XCTAssertNil(sink.notice)
        try await next(30)
        try await until { store.samples(for: self.site.id).count == 5 }
        XCTAssertNil(sink.notice)
        try await next(5)
        try await until { sink.notice != nil }
        XCTAssertEqual(sink.notice?.mood, .success)
        XCTAssertEqual(store.events.first?.duration(at: clock.now), 65)
        XCTAssertEqual(store.events.first?.resolved, true)
        XCTAssertEqual(store.status(for: .external), .normal)
        store.setAutomatic(false)
        XCTAssertTrue(store.paused)
        XCTAssertNil(sink.notice)
        try await until { self.clock.waits.isEmpty }
        store.checkNow()
        try await until { !store.running }
        XCTAssertFalse(store.paused)
        XCTAssertEqual(store.samples(for: site.id).count, 7)
        XCTAssertTrue(clock.waits.isEmpty)
    }

    func testStableHighLatencyOnlyAlertsForASustainedJumpAndRecoversAtUsualLatency() async throws {
        let defaults = try preferences()
        let sink = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        let store = make(defaults, sink: sink)
        defer { store.stop(); sink.setPetVisible(false) }
        sink.setEnabled(.networkHealth, true)
        sink.setPetVisible(true)
        let target = site
        store.updatePath(wifi)
        store.save(.init(targets: [target]))

        func measure(_ milliseconds: Double, after seconds: TimeInterval = 30, line: UInt = #line) async throws {
            responses.values[target.id] = [.init(milliseconds: milliseconds)]
            if store.automatic { try await next(seconds, line: line) }
            else { store.setAutomatic(true) }
            try await until({ self.clock.waits.count == 1 }, line: line)
        }

        for latency in [1500.0, 1200, 1800, 1000, 2000, 1400, 1600] {
            try await measure(latency)
            XCTAssertFalse(store.reviewPending)
            XCTAssertEqual(store.status(for: .external), .normal)
            XCTAssertTrue(store.events.isEmpty)
            XCTAssertNil(sink.notice)
        }

        for (latency, delay) in [(3000.0, 30.0), (3600.0, 5.0)] {
            try await measure(latency, after: delay)
            XCTAssertTrue(store.reviewPending)
            XCTAssertTrue(store.events.isEmpty)
            XCTAssertNil(sink.notice)
        }
        try await measure(4000, after: 5)
        XCTAssertEqual(store.status(for: .external), .slow)
        XCTAssertEqual(store.events.count, 1)
        let alert = try XCTUnwrap(sink.notice)
        XCTAssertEqual(alert.mood, .alarm)
        XCTAssertEqual(store.recentAverage(for: target.id), 1500)
        XCTAssertTrue(alert.detail.contains("近期平均 1500 ms"))
        XCTAssertTrue(alert.detail.contains("4000 ms"))
        alert.onDisplay?()
        sink.respond(to: alert.id)

        try await measure(3400, after: 20)
        XCTAssertEqual(store.status(for: .external), .slow)
        XCTAssertNil(sink.notice)
        try await measure(1500)
        XCTAssertTrue(store.reviewPending)
        XCTAssertNil(sink.notice)
        try await measure(1700, after: 5)
        XCTAssertEqual(store.status(for: .external), .normal)
        XCTAssertEqual(store.events.count, 1)
        XCTAssertEqual(store.events.first?.resolved, true)
        XCTAssertEqual(store.events.first?.duration(at: clock.now), 65)
        let recovery = try XCTUnwrap(sink.notice)
        XCTAssertEqual(recovery.mood, .success)
        sink.respond(to: recovery.id)
        try await measure(1200, after: 25)
        XCTAssertNil(sink.notice)
        XCTAssertFalse(store.reviewPending)
    }

    func testTwoTimeoutsThenSuccessNeverOpenIncident() async throws {
        let store = make(try preferences())
        defer { store.stop() }
        store.save(.init(targets: [site]))
        responses.values[site.id] = [timeout, timeout]
        store.setAutomatic(true)
        XCTAssertFalse(store.running)
        store.updatePath(wifi)
        try await next(5)
        try await next(5)
        try await until { self.clock.waits.count == 1 }
        XCTAssertEqual(clock.waits.values.first?.0, 20)
        XCTAssertEqual(store.status(for: .external), .normal)
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertEqual(responses.calls.count, 3)
    }

    func testGroupSummaryAndBubbleDistinguishOneFailureFromAllTargetsTimingOut() async throws {
        let defaults = try preferences()
        let sink = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        let store = make(defaults, sink: sink)
        defer { store.stop(); sink.setPetVisible(false) }
        let other = NetworkTarget(group: .external, name: "备用", address: "https://other.invalid")
        store.save(.init(targets: [local, site, other]))
        store.updatePath(wifi)
        responses.values[site.id] = [timeout]
        store.checkNow()
        try await until { !store.running }
        XCTAssertEqual(store.summary, "内网正常，外网部分异常")
        sink.setEnabled(.networkHealth, true)
        sink.setPetVisible(true)
        for target in [site, other] { responses.values[target.id] = [timeout, timeout, timeout] }
        store.setAutomatic(true)
        try await next(5)
        try await next(5)
        try await until { sink.notice != nil }
        XCTAssertEqual(store.summary, "内网正常，外网目标均异常")
        XCTAssertEqual(sink.notice?.detail, "本轮内网正常。2 个目标均连续 3 次请求超时。")
        XCTAssertEqual(store.events.count, 2)
    }

    func testEditsRetainIndependentIncidentsAndDoNotResendAlerts() async throws {
        let defaults = try preferences()
        let sink = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        let store = make(defaults, sink: sink)
        defer { store.stop(); sink.setPetVisible(false) }
        sink.setEnabled(.networkHealth, true)
        sink.setPetVisible(true)
        store.updatePath(wifi)
        let publicSite = NetworkTarget(group: .internet, name: "公共服务", address: "https://public.invalid")
        store.save(.init(targets: [local, publicSite, site]))
        responses.values[site.id] = Array(repeating: timeout, count: 5)
        store.setAutomatic(true)
        try await next(5)
        try await next(5)
        try await until { sink.notice != nil }
        let alert = try XCTUnwrap(sink.notice)
        XCTAssertTrue(alert.detail.contains("内网和公网正常"))
        XCTAssertFalse(alert.detail.contains("invalid"))
        alert.onDisplay?()
        sink.respond(to: alert.id)
        let original = try XCTUnwrap(store.events.first)

        var draft = store.settings
        draft.targets[0].name = "路由器"
        draft.targets.swapAt(1, 2)
        store.save(draft)
        XCTAssertFalse(store.running)
        XCTAssertEqual(store.samples(for: site.id).count, 3)
        draft.interval = 60
        draft.targets[0].address = "10.0.0.3"
        store.save(draft)
        XCTAssertTrue(store.samples(for: local.id).isEmpty)
        try await until { !store.running && self.clock.waits.count == 1 && self.clock.waits.values.first?.0 == 60 }
        XCTAssertEqual(store.samples(for: site.id).count, 4)
        XCTAssertEqual(store.samples(for: publicSite.id).count, 2)
        XCTAssertEqual(store.events, [original])
        XCTAssertNil(sink.notice)
        try await next(60)
        try await until { store.samples(for: self.site.id).count == 5 }
        XCTAssertNil(sink.notice)
        try await next(60)
        try await next(5)
        try await until { sink.notice != nil }
        XCTAssertEqual(sink.notice?.mood, .success)
        XCTAssertEqual(store.events.first?.id, original.id)
        XCTAssertEqual(store.events.first?.resolved, true)
    }

    func testEnablingTargetAlertsDoesNotReplayExistingIncidentAndDeletingStopsIt() async throws {
        let defaults = try preferences()
        let sink = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        let store = make(defaults, sink: sink)
        defer { store.stop(); sink.setPetVisible(false) }
        sink.setEnabled(.networkHealth, true)
        sink.setPetVisible(true)
        store.updatePath(wifi)
        var muted = site
        muted.alerts = false
        store.save(.init(targets: [muted, local]))
        responses.values[site.id] = Array(repeating: timeout, count: 4)
        store.setAutomatic(true)
        try await next(5)
        try await next(5)
        try await until { !store.events.isEmpty }
        store.save(.init(targets: [site, local]))
        try await next(20)
        try await until { store.samples(for: self.site.id).count == 4 }
        XCTAssertNil(sink.notice)
        store.save(.init(targets: [local]))
        XCTAssertEqual(store.events.count, 1)
        XCTAssertNotNil(store.events.first?.end)
        XCTAssertEqual(store.events.first?.resolved, false)
        XCTAssertTrue(store.samples(for: site.id).isEmpty)
        XCTAssertNil(sink.notice)
    }

    func testShortHandoffAndSleepDoNotCreateAnOutageOrApplyOldSamples() async throws {
        let store = make(try preferences())
        defer { store.stop() }
        store.save(.init(targets: [site]))
        store.updatePath(wifi)
        store.setAutomatic(true)
        try await until { !self.clock.waits.isEmpty }
        store.updatePath(.init())
        store.updatePath(wired)
        XCTAssertTrue(store.reconnecting)
        try await until { self.clock.waits.count == 1 && self.clock.waits.values.first?.0 == 5 }
        try await next(5)
        try await until { self.responses.calls.count == 2 && !store.running }
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertEqual(store.path, wired)
        XCTAssertEqual(store.samples(for: site.id).count, 1)
        store.willSleep()
        clock.now.addTimeInterval(3600)
        store.updatePath(.init())
        store.checkNow()
        try await until { self.clock.waits.isEmpty }
        XCTAssertEqual(responses.calls.count, 2)
        store.didWake()
        store.updatePath(wired)
        XCTAssertTrue(store.reconnecting)
        try await next(5)
        try await until { self.responses.calls.count == 3 && !store.running }
        XCTAssertTrue(store.events.isEmpty)
    }

    func testOfflineSuppressesExternalChecksButStillMeasuresLANAndRestoresAfterSettling() async throws {
        let store = make(try preferences())
        defer { store.stop() }
        store.save(.init(targets: [site, local]))
        store.updatePath(.init())
        store.setAutomatic(true)
        XCTAssertTrue(store.reconnecting)
        XCTAssertTrue(store.events.isEmpty)
        try await next(5)
        try await until { !self.clock.waits.isEmpty }
        XCTAssertEqual(responses.calls, [local])
        XCTAssertEqual(store.status(for: .lan), .normal)
        XCTAssertEqual(store.status(for: .external), .paused)
        XCTAssertEqual(store.events.count, 1)
        XCTAssertNil(store.events.first?.targetID)
        store.updatePath(wifi)
        try await until { self.clock.waits.count == 1 && self.clock.waits.values.first?.0 == 5 }
        try await next(5)
        try await until { self.responses.calls.count == 3 && !store.running }
        XCTAssertEqual(store.events.first?.resolved, true)
        XCTAssertEqual(store.events.first?.duration(at: clock.now), 10)
        XCTAssertEqual(store.status(for: .external), .normal)
    }

    func testSaveRejectsStaleCompletionsAndDisabledGroupsStopAllScheduling() async throws {
        let defaults = try preferences()
        let store = make(defaults)
        defer { store.stop() }
        store.save(.init(targets: [site]))
        responses.blocked.insert(site.address)
        store.updatePath(wifi)
        store.setAutomatic(true)
        try await until { self.responses.outstanding[self.site.address] != nil }
        var replacement = store.settings
        replacement.targets[0].address = "https://two.invalid/health"
        store.save(replacement)
        try await until { self.responses.completed == 1 && !store.running }
        responses.outstanding.removeValue(forKey: site.address)?.resume(returning: timeout)
        try await until { self.responses.completed == 2 }
        XCTAssertEqual(store.samples(for: site.id).count, 1)
        XCTAssertEqual(store.status(for: .external), .normal)
        let restored = make(defaults)
        XCTAssertTrue(restored.automatic)
        XCTAssertFalse(restored.running)
        XCTAssertEqual(restored.settings, replacement)
        XCTAssertTrue(restored.samples(for: site.id).isEmpty)
        replacement.groups[.external]?.enabled = false
        store.save(replacement)
        XCTAssertFalse(store.automatic)
        XCTAssertFalse(make(defaults).automatic)
        XCTAssertTrue(store.samples(for: site.id).isEmpty)
        XCTAssertTrue(store.events.isEmpty)
        try await until { self.clock.waits.isEmpty }
    }

    func testRateLimitedEndpointIsSkippedUntilRetryAfterIncludingManualChecks() async throws {
        let store = make(try preferences())
        defer { store.stop() }
        store.save(.init(targets: [site, local]))
        responses.values[site.id] = [.init(milliseconds: 45, failure: .http(429), retryAfter: 120)]
        store.updatePath(wifi)
        store.checkNow()
        try await until { !store.running }
        XCTAssertEqual(store.nextAllowedCheck(for: site), clock.now + 120)
        clock.now.addTimeInterval(60)
        store.checkNow()
        try await until { !store.running }
        XCTAssertEqual(responses.calls.filter { $0.id == site.id }.count, 1)
        XCTAssertEqual(responses.calls.filter { $0.id == local.id }.count, 2)
        clock.now.addTimeInterval(60)
        store.checkNow()
        try await until { !store.running }
        XCTAssertEqual(responses.calls.filter { $0.id == site.id }.count, 2)
        XCTAssertNil(store.nextAllowedCheck(for: site))
    }

    func testNetworkChangePreservesRetryAfterFromAnUnfinishedRound() async throws {
        let store = make(try preferences())
        defer {
            store.stop()
            responses.outstanding.removeValue(forKey: local.address)?.resume(returning: timeout)
        }
        store.save(.init(targets: [site, local]))
        responses.values[site.id] = [.init(failure: .http(429), retryAfter: 120)]
        responses.blocked.insert(local.address)
        store.updatePath(wifi)
        store.setAutomatic(true)
        try await until { self.responses.outstanding[self.local.address] != nil && store.nextAllowedCheck(for: self.site) != nil }
        XCTAssertTrue(store.samples(for: site.id).isEmpty)

        store.updatePath(wired)
        responses.blocked.remove(local.address)
        responses.outstanding.removeValue(forKey: local.address)?.resume(returning: timeout)
        try await next(5)
        try await until { !store.running && store.samples(for: self.local.id).count == 1 }
        XCTAssertEqual(responses.calls.filter { $0.id == site.id }.count, 1)
        XCTAssertEqual(store.nextAllowedCheck(for: site), clock.now + 115)
        XCTAssertTrue(store.samples(for: site.id).isEmpty)
    }

    func testCorruptPreferencesDisableAutomaticMonitoringAndCannotReplaceValidatedSettings() throws {
        let defaults = try preferences()
        defaults.set(Data("{\"automatic\":true}".utf8), forKey: "networkHealth.preferences.v1")
        let store = make(defaults)
        XCTAssertFalse(store.automatic)
        let valid = store.settings
        var invalid = valid
        invalid.targets[1].address = "https://user:pass@example.invalid"
        store.save(invalid)
        XCTAssertEqual(store.settings, valid)
        XCTAssertTrue(responses.calls.isEmpty)
    }
}
