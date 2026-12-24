import XCTest
@testable import inchspace

@MainActor
final class NetworkPetAlertTests: XCTestCase {
    @MainActor private final class Source: NetworkPetSource {
        var automatic = true
        var path: NetworkHealthPath?
        var destinations: [UUID?] = []
        var requests = 0
        var checks = 0
        func reveal(_ targetID: UUID?) { destinations.append(targetID) }
        func checkNow() { checks += 1 }
    }

    @MainActor private struct Fixture {
        let source = Source()
        let sink: PetAlertSink
        let bridge: NetworkPetAlertBridge

        init(_ defaults: UserDefaults) {
            sink = PetAlertSink(defaults: defaults, showWorkspace: { [source] in source.requests += 1 }, factory: { _, _ in nil })
            bridge = NetworkPetAlertBridge(sink: sink, store: source)
            sink.setEnabled(.networkHealth, true)
            sink.setPetVisible(true)
        }
    }

    private func fixture() throws -> Fixture {
        let suite = "NetworkPetAlertTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return Fixture(try XCTUnwrap(UserDefaults(suiteName: suite)))
    }

    private func issue(target: UUID? = UUID(), slow: Bool = false) -> NetworkHealthNotice {
        .init(id: UUID(), targetID: target, group: target == nil ? nil : .external,
              title: target == nil ? "本机暂无可用上网连接" : slow ? "外网响应较慢" : "外网目标未响应",
              detail: "请检查连接。", offline: target == nil, slow: slow)
    }

    private func recovery(_ issue: NetworkHealthNotice) -> NetworkHealthNotice {
        .init(id: issue.id, targetID: issue.targetID, group: issue.group, title: "已恢复",
              detail: "异常持续 36 秒。", offline: issue.offline, slow: false)
    }

    func testDisabledMonitoringDoesNotStartFromPetSettings() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        f.source.automatic = false
        f.sink.setEnabled(.networkHealth, false)
        XCTAssertTrue(PetAlertSettings.search("桌宠 网络延迟").kinds.contains(.networkHealth))
        f.sink.setEnabled(.networkHealth, true)
        XCTAssertEqual(f.sink.stateText(for: .networkHealth), "待开启自动监测")
        XCTAssertEqual(f.sink.enabled, [.networkHealth])
        XCTAssertFalse(f.source.automatic)
        f.bridge.update([issue()], recovered: [])
        XCTAssertNil(f.sink.notice)
        XCTAssertEqual(f.source.checks, 0)
    }

    func testOnlyDisplayedIncidentsRecoverEvenWhenBubblesAreQueuedOrHiddenForCapture() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        let meeting = PetAlert(kind: .calendar, title: "会议")
        f.sink.setEnabled(.calendar, true)
        f.sink.post(meeting)
        let first = issue()
        f.bridge.update([first], recovered: [])
        XCTAssertEqual(f.sink.notice?.id, meeting.id)
        f.bridge.update([], recovered: [recovery(first)])
        f.sink.respond(to: meeting.id)
        XCTAssertNil(f.sink.notice)

        let second = issue()
        f.sink.setPaused(true)
        f.bridge.update([second], recovered: [])
        XCTAssertEqual(f.sink.notice?.title, second.title)
        f.bridge.update([], recovered: [recovery(second)])
        f.sink.setPaused(false)
        XCTAssertNil(f.sink.notice)
    }

    func testCombinedSlowAlertsRecoverOnlyOnceAndNewIssueInvalidatesRecovery() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        f.sink.options.keepMissed = true
        let items = [issue(slow: true), issue(slow: true)]
        f.bridge.update(items, recovered: [])
        let alert = try XCTUnwrap(f.sink.notice)
        XCTAssertEqual(alert.mood, .alarm)
        XCTAssertTrue(alert.detail.contains("2 个目标"))
        alert.onDisplay?()
        f.sink.remember(alert: alert)
        f.sink.respond(to: alert.id)
        f.bridge.update(items, recovered: [])
        XCTAssertNil(f.sink.notice)

        f.bridge.update([], recovered: items.map(recovery))
        let restored = try XCTUnwrap(f.sink.notice)
        XCTAssertEqual(restored.mood, .success)
        XCTAssertTrue(restored.detail.contains("36 秒"))
        XCTAssertTrue(f.sink.missed.isEmpty)
        f.bridge.update([], recovered: [])
        XCTAssertEqual(f.sink.notice?.id, restored.id)
        f.bridge.update([], recovered: items.map(recovery))
        let next = issue(target: items[0].targetID)
        f.bridge.update([next], recovered: [])
        XCTAssertEqual(f.sink.notice?.title, next.title)
        f.bridge.reset()
        XCTAssertNil(f.sink.notice)
    }

    func testChangingPathDropsQueuedRecoveryFromPreviousConnection() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        let item = issue()
        f.bridge.update([item], recovered: [])
        let alert = try XCTUnwrap(f.sink.notice)
        alert.onDisplay?()
        f.sink.respond(to: alert.id)
        let meeting = PetAlert(kind: .calendar, title: "会议")
        f.sink.setEnabled(.calendar, true)
        f.sink.post(meeting)
        f.bridge.update([], recovered: [recovery(item)])
        XCTAssertEqual(f.sink.notice?.id, meeting.id)
        f.bridge.pathChanged()
        f.bridge.update([], recovered: [])
        f.sink.respond(to: meeting.id)
        XCTAssertNil(f.sink.notice)
    }

    func testChangingPathPreservesDisplayedOfflineIncidentButExpiresItsRecovery() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        f.sink.options.keepMissed = true
        let offline = issue(target: nil)
        f.bridge.update([offline], recovered: [])
        let alert = try XCTUnwrap(f.sink.notice)
        alert.onDisplay?()
        f.bridge.pathChanged()
        f.bridge.update([offline], recovered: [])
        XCTAssertEqual(f.sink.notice?.id, alert.id)
        f.bridge.update([], recovered: [recovery(offline)])
        let restored = try XCTUnwrap(f.sink.notice)
        XCTAssertEqual(restored.mood, .success)
        f.sink.remember(alert: restored)
        XCTAssertEqual(f.sink.missed.count, 1)
        f.bridge.pathChanged()
        XCTAssertFalse(restored.isValid())
        XCTAssertNil(f.sink.notice)
        XCTAssertTrue(f.sink.missed.isEmpty)
    }

    func testSeverityChangeRetiresOriginalBubbleWithoutRepeatingIncident() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        let item = issue()
        f.bridge.update([item], recovered: [])
        let alert = try XCTUnwrap(f.sink.notice)
        alert.onDisplay?()
        let slow = NetworkHealthNotice(id: item.id, targetID: item.targetID, group: item.group,
                                       title: "外网目标已连接，响应仍慢", detail: "连续 3 次超过阈值。", offline: false, slow: true)
        f.bridge.update([slow], recovered: [])
        XCTAssertFalse(alert.isValid())
        XCTAssertNil(f.sink.notice)
        f.bridge.update([item], recovered: [])
        XCTAssertFalse(alert.isValid())
        XCTAssertNil(f.sink.notice)
        f.bridge.update([], recovered: [recovery(item)])
        XCTAssertEqual(f.sink.notice?.mood, .success)
    }

    func testPartiallyResolvedBatchExpiresWhileQueuedWithoutAnnouncingRecovery() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        let meeting = PetAlert(kind: .calendar, title: "会议")
        f.sink.setEnabled(.calendar, true)
        f.sink.post(meeting)
        let first = issue(), second = issue()
        f.bridge.update([first, second], recovered: [])
        XCTAssertEqual(f.sink.notice?.id, meeting.id)
        f.bridge.update([second], recovered: [recovery(first)])
        f.sink.respond(to: meeting.id)
        XCTAssertNil(f.sink.notice)
        f.bridge.update([], recovered: [recovery(second)])
        XCTAssertNil(f.sink.notice)
    }

    func testNoBackfillAfterMuteHidingDisablingOrFocus() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        for toggle: (Bool) -> Void in [
            { f.sink.mute(until: $0 ? nil : Date().addingTimeInterval(120)) },
            { f.sink.setPetVisible($0) },
            { f.sink.setEnabled(.networkHealth, $0) }
        ] {
            let item = issue()
            toggle(false)
            f.bridge.update([item], recovered: [])
            toggle(true)
            f.bridge.update([item], recovered: [])
            XCTAssertNil(f.sink.notice)
            f.bridge.update([], recovered: [recovery(item)])
            XCTAssertNil(f.sink.notice)
        }
        f.sink.setEnabled(.focus, true)
        f.sink.options.importantOnly = true
        f.sink.companion.begin(.focus, minutes: 25)
        f.bridge.update([issue()], recovered: [])
        XCTAssertNil(f.sink.notice)
        let offline = issue(target: nil)
        f.bridge.update([offline], recovered: [])
        XCTAssertEqual(f.sink.notice?.title, offline.title)
        XCTAssertEqual(f.sink.notice?.priority, 4)
    }

    func testWiFiSignalsOnlyCoalesceWithAnActualDefaultPathOutage() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        f.sink.setEnabled(.network, true)
        f.sink.setEnabled(.wifiRestored, true)
        let ethernet = NetworkHealthPath(connected: true, interface: "以太网", ipv4: [], ipv6: [], gateway: nil, dns: [], device: "en1")
        f.source.path = ethernet
        XCTAssertFalse(f.bridge.handlesWiFiChange(restored: false))
        XCTAssertFalse(f.bridge.handlesWiFiChange(restored: true))
        f.source.path = .init(connected: false, interface: "未知", ipv4: [], ipv6: [], gateway: nil, dns: [], device: "")
        XCTAssertTrue(f.bridge.handlesWiFiChange(restored: false))
        let offline = issue(target: nil)
        f.bridge.update([offline], recovered: [])
        let alert = try XCTUnwrap(f.sink.notice)
        alert.onDisplay?()
        f.source.path = ethernet
        XCTAssertTrue(f.bridge.handlesWiFiChange(restored: true))
        f.bridge.update([], recovered: [recovery(offline)])
        XCTAssertEqual(f.sink.notice?.mood, .success)
        XCTAssertFalse(f.bridge.handlesWiFiChange(restored: true))
        f.sink.setEnabled(.networkHealth, false)
        XCTAssertEqual(f.sink.enabled, [.network, .wifiRestored])
        XCTAssertNil(f.sink.notice)
    }

    func testFourSecondWiFiLossSuppressesOnlyItsMatchingRecoveryBeforeOfflineConfirmation() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        f.sink.setEnabled(.network, true)
        f.sink.setEnabled(.wifiRestored, true)
        var signals = PetSystemSignals()
        XCTAssertFalse(signals.wifiRecovered(connected: true, uptime: 0))
        f.bridge.beginWiFiInterruption()
        XCTAssertFalse(signals.wifiRecovered(connected: false, uptime: 1))
        f.source.path = .init()
        f.bridge.pathChanged()
        // Three seconds after disconnect, the old Wi-Fi monitor defers to the default path.
        XCTAssertTrue(f.bridge.handlesWiFiChange(restored: false))
        f.source.path = .init(connected: true, interface: "Wi-Fi", device: "en0")
        f.bridge.pathChanged()
        XCTAssertTrue(signals.wifiRecovered(connected: true, uptime: 5))
        XCTAssertTrue(f.bridge.handlesWiFiChange(restored: true))
        XCTAssertFalse(f.bridge.handlesWiFiChange(restored: true))
        XCTAssertNil(f.sink.notice)
        f.bridge.beginWiFiInterruption()
        f.source.path = .init(connected: true, interface: "以太网", device: "en1")
        XCTAssertFalse(f.bridge.handlesWiFiChange(restored: false))
        XCTAssertFalse(f.bridge.handlesWiFiChange(restored: true))
    }

    func testWiFiPairingDoesNotLeakAcrossIndependentSwitchesOrMonitoringReset() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        f.sink.setEnabled(.network, true)
        f.source.path = .init()
        XCTAssertTrue(f.bridge.handlesWiFiChange(restored: false))
        f.sink.setEnabled(.wifiRestored, true)
        XCTAssertFalse(f.bridge.handlesWiFiChange(restored: true))
        XCTAssertTrue(f.bridge.handlesWiFiChange(restored: false))
        f.sink.setEnabled(.network, false)
        XCTAssertFalse(f.bridge.handlesWiFiChange(restored: true))
        f.sink.setEnabled(.network, true)
        XCTAssertTrue(f.bridge.handlesWiFiChange(restored: false))
        f.bridge.beginWiFiInterruption()
        XCTAssertFalse(f.bridge.handlesWiFiChange(restored: true))
        XCTAssertTrue(f.bridge.handlesWiFiChange(restored: false))
        f.bridge.reset()
        XCTAssertFalse(f.bridge.handlesWiFiChange(restored: true))
    }

    func testRecoveryDuringQuietHoursIsDroppedAndLaterNewRecoveriesStillShow() throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        let first = issue(), second = issue()
        f.bridge.update([first, second], recovered: [])
        let alert = try XCTUnwrap(f.sink.notice)
        alert.onDisplay?()
        f.sink.mute(until: Date().addingTimeInterval(120))
        f.bridge.update([second], recovered: [recovery(first)])
        f.sink.mute(until: nil)
        f.bridge.update([second], recovered: [])
        XCTAssertNil(f.sink.notice)
        f.bridge.update([], recovered: [recovery(second)])
        XCTAssertEqual(f.sink.notice?.title, recovery(second).title)
    }

    func testQuickActionsNavigateAfterEditingAndRetestOnlyOnRequest() async throws {
        let f = try fixture()
        defer { f.sink.setPetVisible(false) }
        let item = issue()
        f.bridge.update([item], recovered: [])
        let alert = try XCTUnwrap(f.sink.notice)
        XCTAssertEqual(alert.actions.map(\.title), ["查看详情", "重新检测", "打开网络设置"])
        alert.onDisplay?()
        f.sink.respond(to: alert.id, action: 0)
        for _ in 0..<50 where f.source.requests < 1 { await Task.yield() }
        XCTAssertNil(f.sink.takeRequest(blocked: true))
        let retry = try XCTUnwrap(f.sink.notice)
        XCTAssertTrue(f.source.destinations.isEmpty)
        f.sink.respond(to: retry.id, action: 0)
        for _ in 0..<50 where f.source.requests < 2 { await Task.yield() }
        guard case .tool(.networkHealth, let perform) = f.sink.takeRequest() else { return XCTFail("Missing detail request") }
        perform()
        XCTAssertEqual(f.source.destinations, [item.targetID])
        XCTAssertEqual(f.source.checks, 0)
        f.bridge.update([], recovered: [recovery(item)])
        perform() // A delayed route cannot select an expired event.
        XCTAssertEqual(f.source.destinations, [item.targetID])
        let restored = try XCTUnwrap(f.sink.notice)
        f.sink.respond(to: restored.id, action: 1)
        for _ in 0..<50 where f.source.checks == 0 { await Task.yield() }
        XCTAssertEqual(f.source.checks, 1)
        XCTAssertNil(f.sink.takeRequest())
    }
}
