import Foundation
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class NetworkHealthViewTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let suite = "NetworkHealthViewTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    func testToolFitsSmallAndLargeWindowsAndNeverStartsProbesOnAppearance() async throws {
        let defaults = try defaults()
        let store = NetworkHealthStore(defaults: defaults)
        let sink = PetAlertSink(defaults: defaults)
        for width: CGFloat in [540, 1080] {
            let panel = try ReviewPanelTestHost(NetworkHealthView(store: store, petSink: sink), width: width, height: 510)
            defer { panel.close() }
            let text = try await panel.waitFor("立即检测")
            XCTAssertTrue(text.contains("网络状态"), text)
            XCTAssertTrue(text.contains("桌宠提醒设置…"), text)
            XCTAssertEqual(panel.buttonEnabled("立即检测"), false)
            XCTAssertLessThanOrEqual(panel.view.bounds.width, width)
            XCTAssertLessThanOrEqual(panel.view.bounds.height, 510)
            XCTAssertFalse(store.automatic)
            XCTAssertFalse(store.running)
            XCTAssertNil(store.lastCheck)
            XCTAssertFalse(sink.enabled.contains(.networkHealth))
        }
    }

    func testMonitoringControlsExposeSeparateAutomaticAndPetSwitches() async throws {
        let defaults = try defaults()
        let store = NetworkHealthStore(defaults: defaults)
        let sink = PetAlertSink(defaults: defaults)
        // Host the controls directly because the dashboard's scroll view can hide its AX children.
        let controls = NetworkMonitoringControls(store: store, petSink: sink) { XCTFail("Unexpected request") }
        let panel = try ReviewPanelTestHost(controls, width: 440, height: 60)
        defer { panel.close() }
        let text = try await panel.waitFor("自动监测")
        XCTAssertTrue(text.contains("桌宠提醒"), text)
        store.setAutomatic(true)
        defer { store.setAutomatic(false) }
        try await panel.waitFor("每 \(store.settings.interval) 秒")
        XCTAssertTrue(sink.enabled.isEmpty)
    }

    func testConfirmationReflectsOnlyEnabledGroupsAndTargetsAndGateway() async throws {
        var settings = NetworkHealthSettings.initial
        settings.targets.append(.init(group: .internet, name: "已停用站点", address: "https://disabled.invalid", enabled: false))
        settings.groups[.external]?.enabled = false
        let review = NetworkProbeReview(settings: settings, gateway: "192.168.50.1")
        XCTAssertNotEqual(review, NetworkProbeReview(settings: settings, gateway: "192.168.50.2"))
        let checked = try XCTUnwrap(settings.targets.first { $0.group == .internet })
        let omitted = try XCTUnwrap(settings.targets.first { $0.group == .external })
        for mode: NetworkProbeConfirmation.Mode in [.once, .automatic, .changes] {
            let panel = try ReviewPanelTestHost(NetworkProbeConfirmation(review: review, mode: mode,
                confirm: { XCTFail("Unexpected request") }, cancel: {}), width: 560, height: 520)
            defer { panel.close() }
            let text = try await panel.waitFor("192.168.50.1")
            XCTAssertTrue(text.contains(checked.address), text)
            XCTAssertFalse(text.contains(omitted.address), text)
            XCTAssertFalse(text.contains("disabled.invalid"), text)
            XCTAssertFalse(text.contains("延迟阈值"), text)
            XCTAssertEqual(text.contains("每 30 秒"), mode != .once, text)
            XCTAssertEqual(text.contains("仅检测一次"), mode == .once, text)
        }
    }

    func testDraftEditingAndOrderingDoNotChangeTheOriginalSettings() throws {
        let settings = NetworkHealthSettings.initial
        var changed = try XCTUnwrap(settings.targets.first)
        changed.name = "家庭路由器"
        var draft = settings.updating(changed)
        XCTAssertNotEqual(settings.targets.first?.name, changed.name)
        XCTAssertEqual(draft.targets.first, changed)
        draft.move(changed.id, by: -1)
        XCTAssertEqual(draft.targets.first, changed)
        draft.move(changed.id, by: 1)
        XCTAssertEqual(draft.targets[1], changed)
        XCTAssertEqual(settings.targets.first?.id, changed.id)
        let newTarget = settings.newTarget(in: .external)
        XCTAssertEqual(newTarget.timeout, 5)
        XCTAssertEqual(newTarget.method, .https)
        XCTAssertEqual(draft.updating(newTarget).targets.count, settings.targets.count + 1)
        XCTAssertEqual(draft.targets.count, settings.targets.count)
    }

    func testTrendUsesOnlySuccessfulLatenciesAndBreaksTheCurveAtEveryFailure() throws {
        let date = Date(timeIntervalSince1970: 1_000)
        let values: [NetworkSample] = [
            .init(date: date, milliseconds: 10),
            .init(date: date + 1, failure: .timeout),
            .init(date: date + 2, failure: .gatewaySilent),
            .init(date: date + 3, failure: .permission),
            .init(date: date + 4, milliseconds: 100, failure: .http(429)),
            .init(date: date + 5, milliseconds: 30),
            .init(date: date + 6, failure: .unavailable)
        ]
        let stats = NetworkTrendStats(values)
        XCTAssertEqual(stats.mean, 20)
        XCTAssertEqual(stats.deviation, 10)
        XCTAssertEqual(stats.minimum, 10)
        XCTAssertEqual(stats.maximum, 30)
        XCTAssertEqual(stats.timeouts, 1)
        XCTAssertEqual(stats.successRate, 0.5)
        XCTAssertEqual(stats.lastSuccess, date + 5)
        XCTAssertNotEqual(stats.points[0].segment, stats.points[5].segment)
        XCTAssertTrue(NetworkTrendStats.reason(.permission).contains("本地网络"))
        XCTAssertTrue(NetworkTrendStats.reason(.gatewaySilent).contains("网关未响应"))
        XCTAssertFalse(NetworkTrendStats.reason(.gatewaySilent).contains("内网状态待确认"))
        XCTAssertNil(NetworkTrendStats([.init(date: date, failure: .unavailable)]).successRate)
        XCTAssertEqual(NetworkTrendStats.ms(nil), "—")
        let many = [NetworkSample(date: date, milliseconds: 1000)] + Array(repeating: values[0], count: 60)
        XCTAssertEqual(NetworkTrendStats(many).mean, 10)
    }
}
