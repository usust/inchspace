import AppKit
import XCTest
@testable import inchspace

final class HotspotNetworkTests: XCTestCase {
    private let wifi = HotspotInterface(device: "en0", name: "Wi-Fi", kind: .wifi)
    private let ethernet = HotspotInterface(device: "en1", name: "USB LAN", kind: .upstream)

    func testWiFiCannotBeBothSourceAndGuestPort() {
        let network = HotspotNetwork(hasNetworkPath: true, primaryDevices: [wifi.device], interfaces: [wifi, ethernet])
        XCTAssertEqual(network.advice, .singleWiFi)
    }

    func testWiredUplinkAndTwoSeparateRadios() {
        let usbWiFi = HotspotInterface(device: "en4", name: "Wi-Fi", kind: .wifi)
        let wired = HotspotNetwork(hasNetworkPath: true, primaryDevices: [ethernet.device], interfaces: [wifi, ethernet])
        XCTAssertEqual(wired.advice, .configure(source: ethernet, outlets: [wifi]))
        let wireless = HotspotNetwork(hasNetworkPath: true, primaryDevices: [usbWiFi.device], interfaces: [usbWiFi, wifi])
        XCTAssertEqual(wireless.advice, .configure(source: usbWiFi, outlets: [wifi]))
    }

    func testUnknownTunnelAndSplitRoutesRequireSystemConfirmation() {
        for devices in [[], ["utun3"], [wifi.device, ethernet.device]] {
            let network = HotspotNetwork(hasNetworkPath: true, primaryDevices: devices, interfaces: [wifi, ethernet])
            XCTAssertEqual(network.advice, .checkSource)
        }
    }

    func testMissingWiFiAndOffline() {
        XCTAssertEqual(HotspotNetwork(hasNetworkPath: true, primaryDevices: [ethernet.device], interfaces: [ethernet]).advice, .noWiFi)
        XCTAssertEqual(HotspotNetwork(hasNetworkPath: false, primaryDevices: [], interfaces: [wifi]).advice, .offline)
    }

    func testDiagramSeparatesTwoIdenticallyNamedRadiosAndCanPreviewTheReverse() {
        let external = HotspotInterface(device: "en5", name: wifi.name, kind: .wifi)
        let network = HotspotNetwork(hasNetworkPath: true, primaryDevices: [wifi.device], interfaces: [external, wifi])
        XCTAssertEqual(network.routeDiagram(), .init(guestPorts: [external], uplink: wifi))
        XCTAssertEqual(network.routeDiagram(previewUplink: external.device), .init(guestPorts: [wifi], uplink: external))
        XCTAssertNotEqual(external.label, wifi.label)
    }

    func testDiagramDoesNotAnimateWithoutADistinctPair() {
        let single = HotspotNetwork(hasNetworkPath: true, primaryDevices: [wifi.device], interfaces: [wifi])
        XCTAssertEqual(single.routeDiagram(), .init(uplink: wifi))
        XCTAssertFalse(single.routeDiagram().hasBothRoles)
        let tunnel = HotspotNetwork(hasNetworkPath: true, primaryDevices: ["utun3"], interfaces: [wifi, ethernet])
        XCTAssertEqual(tunnel.routeDiagram(previewUplink: "en5"), .init())
    }

    func testClipboardCopyRequiresASuccessfulWriteAndReportsFailure() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let copied = HotspotClipboardWriter.copy("en0", to: pasteboard)

        XCTAssertEqual(copied, .copied)
        XCTAssertEqual(pasteboard.string(forType: .string), "en0")
        XCTAssertEqual(copied.announcement, "已复制")
        XCTAssertNil(copied.errorMessage)

        let failed = HotspotCopyOutcome(didWrite: false)
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(failed.announcement, "复制失败，请重试")
        XCTAssertEqual(failed.errorMessage, "无法复制到剪贴板，请手动选择并复制。")
    }
}
