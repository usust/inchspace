import Foundation
import XCTest
@testable import inchspace

nonisolated final class NetworkHealthSettingsTests: XCTestCase {
    func testDefaultsGiveEachGroupItsOwnTargetsWithFiveSecondTimeouts() {
        let settings = NetworkHealthSettings.initial
        XCTAssertNil(settings.validationError)
        XCTAssertEqual(settings.interval, 30)
        XCTAssertEqual(settings.enabledTargets, settings.targets)
        XCTAssertEqual(settings.targets.filter { $0.method == .gateway }.count, 1)
        for group in NetworkGroup.allCases {
            XCTAssertTrue(settings.isEnabled(group))
            XCTAssertEqual(settings.name(for: group), group.title)
            let members = settings.enabledTargets.filter { $0.group == group }
            XCTAssertGreaterThanOrEqual(members.count, group == .lan ? 1 : 2)
            for member in members {
                XCTAssertEqual(member.timeout, 5)
                if group != .lan {
                    XCTAssertEqual(member.method, .https)
                    XCTAssertNotNil(NetworkTarget.httpsURL(member.address))
                }
            }
        }
    }

    func testConfigurationRoundTripPreservesTargetIDsOrderAndIndependentPreferences() throws {
        var settings = NetworkHealthSettings.initial
        settings.interval = 60
        settings.groups[.lan]?.name = "办公室"
        settings.groups[.internet]?.enabled = false
        settings.targets.reverse()
        settings.targets[0].enabled = false
        settings.targets.insert(.init(group: .lan, name: "存储", method: .ping, address: "10.0.0.10",
                                      timeout: 8, alerts: false), at: 0)
        XCTAssertNil(settings.validationError)
        let data = try JSONEncoder().encode(settings)
        let restored = try JSONDecoder().decode(NetworkHealthSettings.self, from: data)
        XCTAssertEqual(restored, settings)
        XCTAssertEqual(restored.name(for: .lan), "办公室")
        XCTAssertEqual(restored.enabledTargets.first?.id, settings.targets.first?.id)
        XCTAssertEqual(restored.enabledTargets.first?.alerts, false)
        XCTAssertFalse(restored.enabledTargets.contains { $0.group == .internet })
        XCTAssertNil(restored.validationError)
    }

    func testLegacySettingsDiscardOnlyTheFixedLatencyThreshold() throws {
        let id = UUID()
        let legacy = Data("""
        {
          "interval": 45,
          "groups": ["lan", {"name": "办公室", "enabled": true},
                     "internet", {"name": "公网", "enabled": false},
                     "external", {"name": "外网", "enabled": true}],
          "targets": [{"id": "\(id)", "group": "lan", "name": "存储", "method": "ping", "address": "10.0.0.10",
                       "timeout": 8, "threshold": 40, "enabled": true, "alerts": false}]
        }
        """.utf8)
        let restored = try JSONDecoder().decode(NetworkHealthSettings.self, from: legacy)
        XCTAssertNil(restored.validationError)
        XCTAssertEqual(restored.interval, 45)
        XCTAssertEqual(restored.name(for: .lan), "办公室")
        XCTAssertFalse(restored.isEnabled(.internet))
        XCTAssertEqual(restored.targets, [NetworkTarget(id: id, group: .lan, name: "存储", method: .ping,
                                                       address: "10.0.0.10", timeout: 8, alerts: false)])

        let saved = try JSONEncoder().encode(restored)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("\"threshold\""))
        XCTAssertEqual(try JSONDecoder().decode(NetworkHealthSettings.self, from: saved), restored)
    }

    func testGroupSwitchPreservesPerTargetChoicesAndValidatesAllDisabledEntries() {
        var settings = NetworkHealthSettings.initial
        settings.targets = [
            .init(group: .internet, name: "A", address: "https://a.invalid", enabled: false),
            .init(group: .internet, name: "B", address: "https://b.invalid", alerts: false)
        ]
        let visible = [settings.targets[1]]
        XCTAssertEqual(settings.enabledTargets, visible)
        settings.groups[.internet]?.enabled = false
        XCTAssertTrue(settings.enabledTargets.isEmpty)
        XCTAssertNil(settings.validationError)
        settings.groups[.internet]?.enabled = true
        XCTAssertEqual(settings.enabledTargets, visible)
        settings.targets[0].address = "https://a.invalid/?token=private"
        XCTAssertNotNil(settings.validationError)
        settings.targets = []
        XCTAssertTrue(settings.enabledTargets.isEmpty)
        XCTAssertNil(settings.validationError)
    }

    func testOnlyHTTPSURLsWithNoUserInfoQueryOrFragmentCanBeStored() {
        for address in ["https://nas.local", "https://example.invalid:8443/health", "https://[fd00::2]/check",
                        "HTTPS://EXAMPLE.INVALID", "https://[fd00::2]:8443/check",
                        "https://example.invalid/status%20page", "https://192.168.0.10:443/"] {
            XCTAssertNotNil(NetworkTarget.httpsURL(address), address)
        }
        for address in ["example.invalid", "http://example.invalid", "file:///tmp/health", "https://", "https:///path",
                        "https://user@example.invalid", "https://user:password@example.invalid", "https://@example.invalid",
                        "https://%FF:%FF@example.invalid:443/", "https://example.invalid/health?a=%FF", "https://example.invalid/health#%FF",
                        "https://example.invalid/?token=private", "https://example.invalid?", "https://example.invalid#private",
                        "https://example.invalid/path#", "https://example.invalid:0", "https://example.invalid:65536",
                        "https://example.invalid:/path", "https://example.invalid:99999999999999999999999",
                        "https://example.invalid%00", "https://%40example.invalid", "https://%0Aexample.invalid",
                        "https://[not-an-ip]", "https://[fd00::1]:",
                        "https://example.invalid\\somewhere", "https://example.invalid/path with spaces",
                        "https://ex ample.invalid", "https://example.invalid/" + String(repeating: "x", count: 2048)] {
            XCTAssertNil(NetworkTarget.httpsURL(address))
            let target = NetworkTarget(group: .internet, name: "访问检查", address: address)
            XCTAssertNotNil(target.validationError)
            XCTAssertFalse(target.validationError?.contains(address) == true)
        }
    }

    func testLocalMethodsRequireLocalGroupAndSingleAddressOrAutomaticGateway() {
        for group in [NetworkGroup.internet, .external] {
            XCTAssertNotNil(NetworkTarget(group: group, name: "路由器", method: .gateway).validationError)
            XCTAssertNotNil(NetworkTarget(group: group, name: "存储", method: .ping, address: "10.0.0.1").validationError)
        }
        XCTAssertNil(NetworkTarget(group: .lan, name: "路由器", method: .gateway).validationError)
        XCTAssertNotNil(NetworkTarget(group: .lan, name: "路由器", method: .gateway, address: "10.0.0.1").validationError)
        for address in ["", "10.0.0.1:22", "192.168.0.1/24", "fe80::1%en0", "example.invalid", "203.0.113.1"] {
            XCTAssertNotNil(NetworkTarget(group: .lan, name: "存储", method: .ping, address: address).validationError)
        }
    }

    func testRejectsDuplicateIdentityAndEnabledEndpointsAcrossGroups() {
        var settings = NetworkHealthSettings.initial
        let target = NetworkTarget(group: .internet, name: "A", address: "https://example.invalid")
        var duplicate = target
        duplicate.enabled = false
        settings.targets = [target, duplicate]
        XCTAssertNotNil(settings.validationError)
        duplicate.id = UUID()
        duplicate.group = .external
        settings.targets[1] = duplicate
        XCTAssertNil(settings.validationError)
        settings.targets[1].enabled = true
        XCTAssertNotNil(settings.validationError)
        settings.groups[.external]?.enabled = false
        XCTAssertNil(settings.validationError)
        settings.targets = [NetworkTarget(group: .lan, name: "A", method: .gateway),
                            NetworkTarget(group: .lan, name: "B", method: .gateway)]
        XCTAssertNotNil(settings.validationError)
        settings.targets = [NetworkTarget(group: .lan, name: "A", method: .ping, address: "fd00::a"),
                            NetworkTarget(group: .lan, name: "B", method: .ping, address: "FD00:0:0:0:0:0:0:A")]
        XCTAssertNotNil(settings.validationError)
    }

    func testEquivalentHTTPSHostsAndPortsCannotDuplicateChecksButDistinctPathsCan() {
        var settings = NetworkHealthSettings.initial
        settings.targets = [NetworkTarget(group: .internet, name: "A", address: "https://example.invalid"),
                            NetworkTarget(group: .external, name: "B", address: "HTTPS://EXAMPLE.INVALID:443/")]
        XCTAssertNotNil(settings.validationError)
        settings.targets[1].address = "https://example.invalid:8443/"
        XCTAssertNil(settings.validationError)
        settings.targets[0].address = "https://example.invalid/Health"
        settings.targets[1].address = "https://example.invalid/health"
        XCTAssertNil(settings.validationError)
        settings.targets[0].address = "https://[fd00::a]/check"
        settings.targets[1].address = "https://[FD00:0:0:0:0:0:0:A]:443/check"
        XCTAssertNotNil(settings.validationError)
    }

    func testTargetNameAndTimeoutBoundaries() {
        var target = NetworkTarget(group: .lan, name: "路由器", method: .gateway)
        for name in ["", " \t ", "A\nB", "a\u{0}b", String(repeating: "字", count: 33)] {
            target.name = name
            XCTAssertNotNil(target.validationError)
        }
        target.name = String(repeating: "字", count: 32)
        for timeout in [0, 1, 30, 31] {
            target.timeout = timeout
            XCTAssertEqual(target.validationError == nil, (1...30).contains(timeout))
        }
    }

    func testConfigurationBoundsAndIncompleteGroups() {
        var settings = NetworkHealthSettings.initial
        for interval in [9, 10, 3600, 3601] {
            settings.interval = interval
            XCTAssertEqual(settings.validationError == nil, (10...3600).contains(interval))
        }
        settings.interval = 30
        settings.targets = (1...25).map { NetworkTarget(group: .lan, name: "服务 \($0)", address: "https://nas.invalid/\($0)") }
        XCTAssertNotNil(settings.validationError)
        settings.targets.removeLast()
        XCTAssertNil(settings.validationError)
        settings.groups[.lan]?.name = "  "
        XCTAssertNotNil(settings.validationError)
        settings.groups.removeValue(forKey: .lan)
        XCTAssertEqual(settings.name(for: .lan), NetworkGroup.lan.title)
        XCTAssertFalse(settings.isEnabled(.lan))
        XCTAssertNotNil(settings.validationError)
    }
}
