import AppKit
import XCTest
@testable import inchspace

@MainActor
final class XenServerEditorTests: XCTestCase {
    private func draft(_ name: String, _ addresses: [String]) throws -> XenServerDraft {
        let vm = XenRecord(id: "vm", kind: .vm, fields: [
            "name_label": .string(name), "guest_metrics": .string("guest"), "name_description": .string("private notes")
        ])
        let ips = Dictionary(uniqueKeysWithValues: addresses.enumerated().map { ("\($0.offset)/ip", XenValue.string($0.element)) })
        return try XCTUnwrap(XenServerDraft(vm: vm, guestMetrics: ["guest": .dictionary(["networks": .dictionary(ips)])]))
    }

    private func controls<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        if let control = view as? T { return [control] }
        return view.subviews.flatMap { controls(type, in: $0) }
    }

    private func enter(_ value: String, for placeholder: String, in panel: ReviewPanelTestHost) throws {
        let fields = controls(NSTextField.self, in: panel.view)
        let field = try XCTUnwrap(fields.first { $0.placeholderString == placeholder }, placeholder)
        field.stringValue = value
        field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        panel.view.layoutSubtreeIfNeeded()
    }

    private func chooseAuthentication(_ method: ServerAuthentication, in panel: ReviewPanelTestHost) async throws {
        try await panel.waitFor("SSH Agent")
        let picker = try XCTUnwrap(controls(NSSegmentedControl.self, in: panel.view).first { $0.label(forSegment: 2) == "SSH Agent" })
        XCTAssertEqual(picker.selectedSegment, 0)
        picker.selectedSegment = try XCTUnwrap(ServerAuthentication.allCases.firstIndex(of: method))
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        panel.view.layoutSubtreeIfNeeded()
    }

    func testSaveFromXenCreatesStandaloneSSHConnectionAndResetsNextDraft() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary())
        let manager = ServerManager(persistence: persistence)
        let presentation = try ServerEditorPresentation(virtualMachines: [
            draft("构建节点", ["192.0.2.8", "2001:db8::8"]), draft("备用节点", [])
        ])
        XCTAssertNil(presentation.server)
        var selected: Set<UUID>?
        let panel = try ReviewPanelTestHost(ServerEditorView(manager: manager, presentation: presentation) { selected = $0 },
                                            width: 640, height: 515)
        defer { panel.close() }
        let basic = try await panel.waitFor("192.0.2.8")
        XCTAssertTrue(basic.contains("构建节点"), basic)
        XCTAssertFalse(basic.contains("private notes"))
        try enter("deploy", for: "root", in: panel)
        try panel.press("下一步")
        try await chooseAuthentication(.agent, in: panel)
        try panel.press("保存并继续")
        let second = try await panel.waitFor("备用节点")
        XCTAssertEqual(controls(NSTextField.self, in: panel.view).first { $0.placeholderString == "IP 地址或域名" }?.stringValue, "")
        XCTAssertFalse(second.contains("deploy"))
        XCTAssertFalse(second.contains("192.0.2.8"))
        XCTAssertNil(selected)
        try panel.press("跳过此台")

        let reloaded = ServerManager(persistence: persistence)
        XCTAssertEqual(reloaded.servers.count, 1)
        let saved = try XCTUnwrap(reloaded.servers.first)
        XCTAssertEqual(selected, [saved.id])
        XCTAssertEqual(saved.name, "构建节点")
        XCTAssertEqual(saved.endpoint, "deploy@192.0.2.8:22")
        XCTAssertTrue(saved.notes.isEmpty)
        let credential = try XCTUnwrap(reloaded.credential(for: saved))
        XCTAssertEqual(credential.serverID, saved.id)
        XCTAssertEqual(credential.authentication, .agent)
        var opened: Server?
        reloaded.terminalConnectionHandler = { opened = $0 }
        reloaded.connect(to: saved)
        XCTAssertEqual(opened, saved)
    }

    func testManualAddressesAndCredentialsStaySeparateAcrossSaves() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary())
        var passwords: [UUID: String] = [:]
        let store = SSHCredentialStore(storedPassword: { passwords[$0] }, savePassword: { passwords[$1] = $0 },
                                       deletePassword: { passwords[$0] = nil })
        let manager = ServerManager(persistence: persistence, credentialStore: store)
        let presentation = try ServerEditorPresentation(virtualMachines: [draft("虚拟机 A", []), draft("虚拟机 B", [])])
        var selected: Set<UUID>?
        let panel = try ReviewPanelTestHost(ServerEditorView(manager: manager, presentation: presentation) { selected = $0 },
                                            width: 640, height: 515)
        defer { panel.close() }
        for label in ["A", "B"] {
            try await panel.waitFor("虚拟机 \(label)")
            try enter("user", for: "root", in: panel)
            try enter("node-\(label).example", for: "IP 地址或域名", in: panel)
            try panel.press("下一步")
            try await chooseAuthentication(.password, in: panel)
            let password = try XCTUnwrap(panel.control(NSSecureTextField.self))
            XCTAssertEqual(password.stringValue, "")
            try enter("fixture-\(label)", for: "服务器登录密码（可留空）", in: panel)
            try panel.press(label == "A" ? "保存并继续" : "添加服务器")
        }
        let library = try persistence.loadOrMigrate()
        XCTAssertEqual(library.servers.map(\.host), ["node-A.example", "node-B.example"])
        XCTAssertEqual(library.servers.compactMap { passwords[$0.id] }, ["fixture-A", "fixture-B"])
        XCTAssertEqual(selected, Set(library.servers.map(\.id)))
        XCTAssertEqual(Set(library.credentials.map(\.id)).count, 2)
        XCTAssertFalse(try String(contentsOf: persistence.fileURL, encoding: .utf8).contains("fixture-"))
    }

    func testReuseExistingIPv6ConnectionWithoutChangingCredentials() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        let server = Server(name: "已有连接", host: "2001:0db8::7", user: "deploy", credentialID: UUID())
        let credential = SSHCredential(id: server.credentialID, serverID: server.id, authentication: .password)
        try persistence.save(ServerLibrary(servers: [server], credentials: [credential]))
        let store = SSHCredentialStore(storedPassword: { _ in XCTFail(); return nil },
                                       savePassword: { _, _ in XCTFail() }, deletePassword: { _ in XCTFail() })
        let manager = ServerManager(persistence: persistence, credentialStore: store)
        let presentation = try ServerEditorPresentation(virtualMachines: [draft("新名称", ["2001:db8::7"])])
        var selected: Set<UUID>?
        let panel = try ReviewPanelTestHost(ServerEditorView(manager: manager, presentation: presentation) { selected = $0 },
                                            width: 640, height: 515)
        defer { panel.close() }
        try await panel.waitFor("2001:db8::7")
        XCTAssertNil(panel.button("使用已有连接"))
        try enter("deploy", for: "root", in: panel)
        try await panel.waitFor("使用已有连接")
        try panel.press("使用已有连接")
        XCTAssertEqual(selected, [server.id])
        XCTAssertEqual(manager.servers.map(\.name), [server.name])
        XCTAssertEqual(try persistence.loadOrMigrate().credentials, [credential])
    }
}
