import AppKit
import XCTest
@testable import inchspace

@MainActor
final class MacLinkSystemTests: XCTestCase {
    func testHandoffsUseSeparateSystemApplicationsAndOnlySMBCarriesAShare() throws {
        let device = MacLinkDevice(name: "家里的 Mac", host: "Study.LOCAL.", share: "项目 资料#1%?+@")
        let request = MacLinkRequest.files(device)
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(request.applicationID, "com.apple.finder")
        XCTAssertEqual(url.scheme, "smb")
        XCTAssertEqual(url.host, "study.local")
        XCTAssertEqual(url.path, "/" + device.share)
        XCTAssertNil(url.user)
        XCTAssertNil(url.password)
        XCTAssertNil(url.port)
        XCTAssertNil(url.query)
        XCTAssertNil(url.fragment)
        XCTAssertFalse(url.absoluteString.contains(device.name))
        XCTAssertEqual(MacLinkRequest.screen(device).url?.absoluteString, "vnc://study.local")
        XCTAssertEqual(MacLinkRequest.screen(device).applicationID, "com.apple.ScreenSharing")
        XCTAssertEqual(MacLinkRequest.settings.url?.absoluteString, "x-apple.systempreferences:com.apple.Sharing-Settings.extension")
        XCTAssertEqual(MacLinkRequest.settings.applicationID, "com.apple.systempreferences")
        let ipv6 = MacLinkDevice(host: "fd12:0000::AB")
        XCTAssertEqual(MacLinkRequest.files(ipv6).url?.absoluteString, "smb://[fd12::ab]")
        XCTAssertEqual(MacLinkRequest.screen(ipv6).url?.absoluteString, "vnc://[fd12::ab]")
        XCTAssertEqual(MacLinkRequest.files(MacLinkDevice(host: "10.0.0.4")).url?.absoluteString, "smb://10.0.0.4")
        XCTAssertNil(MacLinkRequest.files(MacLinkDevice(host: device.host, share: "../other")).url)
        XCTAssertNil(MacLinkRequest.screen(MacLinkDevice(host: "a:b@host.local")).url)
    }

    func testSystemSharingBlocksPublicSSHEvenOnPort22AndPublicLiteralsInOldRecords() throws {
        let publicSSH = [MacLinkDevice(host: "studio.example", publicSSHPort: 22),
                         MacLinkDevice(host: "10.0.0.4", publicSSHPort: 2222)]
        let addresses = ["203.0.113.4", "100.63.255.254", "100.128.0.1", "172.15.1.2", "172.32.1.2",
                         "[2001:DB8::1]", "2606:4700:4700::1111"]
        for device in publicSSH + addresses.map({ MacLinkDevice(host: $0) }) {
            XCTAssertNoThrow(try device.validated(), device.host)
            XCTAssertFalse(device.allowsSystemSharing, device.host)
            XCTAssertNil(MacLinkRequest.files(device).url, device.host)
            XCTAssertNil(MacLinkRequest.screen(device).url, device.host)
        }
    }

    func testSystemSharingAllowsTrustedNamesAndLocalOrSharedAddressRanges() {
        let addresses = ["studio.vpn.example", "10.1.2.3", "172.16.0.1", "172.31.0.1", "192.168.1.9", "169.254.1.7",
                         "100.64.0.1", "100.127.255.254", "fd12:3456::7"]
        let peer = MacLinkDevice(host: "100.80.1.20", tailnetNodeID: "n123456789ABCDEF")
        XCTAssertFalse(peer.allowsSystemSharing)
        XCTAssertNil(MacLinkRequest.files(peer).url)
        XCTAssertNil(MacLinkRequest.screen(peer).url)
        for device in addresses.map({ MacLinkDevice(host: $0) }) {
            XCTAssertTrue(device.allowsSystemSharing, device.host)
            XCTAssertEqual(MacLinkRequest.files(device).url?.scheme, "smb", device.host)
            XCTAssertEqual(MacLinkRequest.screen(device).url?.scheme, "vnc", device.host)
        }
    }

    func testLocalNetworkDisclosureAndServiceTypesInBundle() throws {
        let bundle = Bundle.main
        let services = try XCTUnwrap(bundle.infoDictionary?["NSBonjourServices"] as? [String])
        XCTAssertEqual(Set(services), ["_inchspace._tcp", "_smb._tcp", "_rfb._tcp", "_ssh._tcp"])
        let disclosure = try XCTUnwrap(bundle.infoDictionary?["NSLocalNetworkUsageDescription"] as? String)
        XCTAssertTrue(disclosure.contains("Mac 互联"))
        XCTAssertTrue(disclosure.contains("网络状态"))
    }

    func testPreferredLocalAddressAndLoginVerification() {
        let path = NetworkHealthPath(connected: true, ipv4: ["192.168.1.5", "127.0.0.1"],
                                     ipv6: ["fe80::2", "fd00::7", "fd00:0::7"], gateway: "192.168.1.1")
        XCTAssertEqual(MacLinkLocal.addresses(host: "Study.local", path: path), ["study.local", "192.168.1.5", "fd00::7"])
        XCTAssertEqual(MacLinkLocal.addresses(host: nil, path: nil), [])
        XCTAssertEqual(SFTPConnection.algorithmLabel(for: "ssh-ed25519 key"), "ED25519")
        XCTAssertEqual(SFTPConnection.algorithmLabel(for: "ecdsa-sha2-nistp256 key"), "ECDSA-SHA2-NISTP256")
    }
}
