import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class MacLinkViewTests: XCTestCase {
    private let sample = MacLinkDevice(name: "书房的 Mac", host: "studio.local", share: "共享资料")
    private var requests = [MacLinkRequest]()
    private var opened: (Server, String?)?

    private func fixture(servers: [Server] = [], credentials: [SSHCredential] = []) throws -> (MacLinkStore, ServerManager) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary(servers: servers, credentials: credentials))
        let manager = ServerManager(persistence: persistence) { _, _, _ in
            XCTFail("The dashboard should never probe a host")
            throw CancellationError()
        }
        return (MacLinkStore(file: root.appending(path: "devices.json")), manager)
    }

    private func page(_ store: MacLinkStore, manager: ServerManager) -> MacLinkView {
        MacLinkView(manager: manager, openSFTP: { self.opened = ($0, $1) }, store: store,
                    openSystem: { self.requests.append($0) })
    }

    func testEmptyAndSavedDeviceAppearWithoutConnectingInSmallAndLargeWindows() async throws {
        for width: CGFloat in [540, 1080] {
            let (store, manager) = try fixture()
            let panel = try ReviewPanelTestHost(page(store, manager: manager), width: width, height: 510)
            defer { panel.close() }
            try await panel.waitFor("手动添加…")
            XCTAssertLessThanOrEqual(panel.view.bounds.width, width)
            XCTAssertLessThanOrEqual(panel.view.bounds.height, 510)
            try store.save(sample)
            try await panel.waitFor(sample.host)
            XCTAssertTrue(manager.servers.isEmpty)
            XCTAssertTrue(requests.isEmpty)
            XCTAssertNil(opened)
        }
    }

    func testIndependentCardActionsAndRejectionOfLocalTargets() async throws {
        // HostingScrollView exposes only part of the dashboard to accessibility hit testing.
        for local in [true, false] {
            var actions: [MacLinkCard.Action] = []
            let card = MacLinkCard(device: sample, logins: [], isLocal: local, opening: false) { actions.append($0) }
            let panel = try ReviewPanelTestHost(card, width: 490, height: 210)
            defer { panel.close() }
            let text = try await panel.waitFor("在访达打开")
            XCTAssertTrue(text.contains("访达共享 · 共享资料"))
            for title in ["在访达打开", "配置远程文件…", "屏幕共享…"] {
                XCTAssertEqual(panel.buttonEnabled(title), !local)
                if !local { try panel.press(title) }
            }
            if local { XCTAssertTrue(actions.isEmpty) }
            else {
                guard actions.count == 3, case .files = actions[0], case .addLogin = actions[1],
                      case .screen = actions[2] else { return XCTFail("Unexpected actions") }
            }
        }
    }

    func testOnlyMatchingDirectLoginWithItsOwnCredentialCanOpenRemoteFiles() async throws {
        let login = Server(name: "工作室", host: "STUDIO.local", user: "alex", credentialID: UUID())
        let other = Server(name: "备用", host: sample.host, user: "other", credentialID: UUID())
        let key = SSHCredential(id: login.credentialID, serverID: login.id, authentication: .agent)
        let incorrect = SSHCredential(id: other.credentialID, serverID: login.id, authentication: .password)
        let (store, manager) = try fixture(servers: [login, other], credentials: [key, incorrect])
        try store.save(sample)
        let logins = sample.logins(in: manager)
        XCTAssertEqual(logins.map(\.id), [login.id])
        let card = MacLinkCard(device: sample, logins: logins, isLocal: false, opening: false) { _ in XCTFail() }
        let cardHost = try ReviewPanelTestHost(card, width: 490, height: 210)
        defer { cardHost.close() }
        let text = try await cardHost.waitFor("SSH 权限")
        XCTAssertTrue(text.contains(login.user))
        let panel = try ReviewPanelTestHost(page(store, manager: manager), width: 690, height: 630)
        defer { panel.close() }
        try await panel.waitFor("远程文件")
        XCTAssertNil(opened)
        try panel.press("远程文件")
        XCTAssertEqual(opened?.0.id, login.id)
        XCTAssertEqual(opened?.1, "~")
        XCTAssertTrue(requests.isEmpty)
    }

    func testEditorRejectsOwnAddressesAndDoesNotSaveUntilConfirmed() async throws {
        let (store, _) = try fixture()
        for host in ["studio.local", "MY.local.", "192.168.1.5"] {
            let editor = MacLinkEditor(store: store, draft: MacLinkDevice(host: host), editing: false, findNearby: false,
                                       localHost: "my.local", localAddresses: ["my.local", "192.168.1.5"])
            let panel = try ReviewPanelTestHost(editor, width: 560, height: 392)
            defer { panel.close() }
            try await panel.waitFor("保存设备")
            XCTAssertEqual(store.devices.count, host == "studio.local" ? 0 : 1)
            try panel.press("保存设备")
            if host != "studio.local" { try await panel.waitFor("这是本机地址") }
            XCTAssertEqual(store.devices.map(\.host), ["studio.local"])
        }
    }

    func testSwitchingRoutesNeverReusesAnAddressOrAnInvalidPort() throws {
        var draft = MacLinkForm(sample)
        XCTAssertEqual(try draft.device(), sample)
        draft.route = .publicSSH
        XCTAssertThrowsError(try draft.device())
        draft.publicHost = "Work.EXAMPLE."
        for port in ["", "65536", "0", "-1", "+22", " 22", "22/22", "８０", "000022"] {
            draft.port = port
            XCTAssertThrowsError(try draft.device(), port)
        }
        for port in [1, 22, 65535] {
            draft.port = String(port)
            let result = try draft.device()
            XCTAssertEqual(result, MacLinkDevice(id: sample.id, name: sample.name, host: "work.example", publicSSHPort: port))
            XCTAssertEqual(try MacLinkForm(result).device(), result)
        }
        draft.route = .local
        XCTAssertEqual(try draft.device(), sample)
        draft.localHost = "203.0.113.1"
        XCTAssertThrowsError(try draft.device())
    }

    func testPublicCardOffersOnlySFTP() async throws {
        let device = MacLinkDevice(name: "工作室", host: "studio.example", publicSSHPort: 2222)
        let server = Server(name: device.title, host: device.host, user: "alex", port: 2222, credentialID: UUID())
        let key = SSHCredential(id: server.credentialID, serverID: server.id, authentication: .agent)
        let (store, manager) = try fixture(servers: [server], credentials: [key])
        try store.save(device)
        let card = MacLinkCard(device: device, logins: [], isLocal: false, opening: false) { _ in XCTFail() }
        let panel = try ReviewPanelTestHost(card, width: 490, height: 210)
        defer { panel.close() }
        let text = try await panel.waitFor("配置远程文件…")
        XCTAssertTrue(text.contains("2222"))
        XCTAssertNil(panel.button("在访达打开"))
        XCTAssertNil(panel.button("屏幕共享…"))
        let dashboard = MacLinkView(manager: manager, openSFTP: { self.opened = ($0, $1) }, store: store,
                                    openSystem: { _ in XCTFail() })
        let host = try ReviewPanelTestHost(dashboard, width: 680, height: 570)
        defer { host.close() }
        try await host.waitFor("远程文件")
        try host.press("远程文件")
        XCTAssertEqual(opened?.0.id, server.id)
        XCTAssertEqual(opened?.0.port, 2222)
    }
}
