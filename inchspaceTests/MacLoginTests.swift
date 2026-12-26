import AppKit
import XCTest
@testable import inchspace

@MainActor
final class MacLoginTests: XCTestCase {
    private func field(_ placeholder: String, in view: NSView) -> NSTextField? {
        if let text = view as? NSTextField, text.placeholderString == placeholder { return text }
        for child in view.subviews {
            if let result = field(placeholder, in: child) { return result }
        }
        return nil
    }

    private func enter(_ value: String, into field: NSTextField, in panel: ReviewPanelTestHost) {
        field.stringValue = value
        field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        panel.view.layoutSubtreeIfNeeded()
    }

    func testMacLoginUserMustBeASingleShortAccountName() {
        for name in ["alex", "alex.wu-2", "_developer", "123abc"] {
            XCTAssertTrue(Server.isValidMacLoginUser(name), name)
        }
        for name in ["", "Alex Wu", "-foo", "..", "alex@studio", "a/b", "a:b", "a\nb", "a\0b", "a;z", " a", String(repeating: "a", count: 256)] {
            XCTAssertFalse(Server.isValidMacLoginUser(name), name)
        }
    }

    func testCreateDirectLoginRequiresAccountAndPasswordWithoutOpeningAConnection() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary())
        var passwords: [UUID: String] = [:]
        let store = SSHCredentialStore(storedPassword: { passwords[$0] }, savePassword: { passwords[$1] = $0 },
                                       deletePassword: { _ in XCTFail() })
        let manager = ServerManager(persistence: persistence, credentialStore: store) { _, _, _ in
            XCTFail("Saving a Mac must not contact it")
            throw CancellationError()
        }
        manager.terminalConnectionHandler = { _ in XCTFail() }
        let presentation = ServerEditorPresentation(macName: "工作室", host: "studio.local")
        XCTAssertNil(presentation.server)
        var selected: Set<UUID>?
        let panel = try ReviewPanelTestHost(ServerEditorView(manager: manager, presentation: presentation) { selected = $0 },
                                            width: 640, height: 515)
        defer { panel.close() }
        let form = try await panel.waitFor("studio.local")
        XCTAssertTrue(form.contains("工作室"))
        XCTAssertFalse(form.contains("跳板机"))
        XCTAssertNil(field("IP 地址或域名", in: panel.view))
        XCTAssertNil(field("22", in: panel.view))
        let user = try XCTUnwrap(field("例如 alex", in: panel.view))
        XCTAssertTrue(user.stringValue.isEmpty)
        enter("alex@studio", into: user, in: panel)
        try panel.press("保存登录")
        try await panel.waitFor("请填写短用户名")
        enter("alex", into: user, in: panel)
        try panel.press("保存登录")
        try await panel.waitFor("请填写对方 Mac 的登录密码")
        XCTAssertTrue(manager.servers.isEmpty)
        XCTAssertNil(selected)
        enter("test-only", into: try XCTUnwrap(panel.control(NSSecureTextField.self)), in: panel)
        try panel.press("保存登录")

        let library = try persistence.loadOrMigrate()
        XCTAssertEqual(library.servers.count, 1)
        let saved = try XCTUnwrap(library.servers.first)
        XCTAssertEqual(selected, [saved.id])
        XCTAssertEqual(saved.name, "工作室")
        XCTAssertEqual(saved.endpoint, "alex@studio.local:22")
        XCTAssertEqual(saved.operatingSystem, .macOS)
        XCTAssertEqual(saved.skipsAutomaticChecks, true)
        XCTAssertNil(saved.jumpHostID)
        XCTAssertTrue(library.history.isEmpty)
        XCTAssertEqual(library.credentials.first?.authentication, .password)
        XCTAssertEqual(library.credentials.first?.serverID, saved.id)
        XCTAssertEqual(passwords[saved.id], "test-only")
        XCTAssertFalse(try String(contentsOf: persistence.fileURL, encoding: .utf8).contains("test-only"))
    }

    func testReuseExistingMacLoginDoesNotChangeItsCredentialsOrChecks() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        let existing = Server(name: "本人", host: "Studio.local", user: "alex", credentialID: UUID())
        let credential = SSHCredential(id: existing.credentialID, serverID: existing.id, authentication: .agent)
        try persistence.save(ServerLibrary(servers: [existing], credentials: [credential]))
        let store = SSHCredentialStore(storedPassword: { _ in XCTFail(); return nil },
                                       savePassword: { _, _ in XCTFail() }, deletePassword: { _ in XCTFail() })
        let manager = ServerManager(persistence: persistence, credentialStore: store)
        let presentation = ServerEditorPresentation(macName: "工作室", host: "studio.local")
        var selected: Set<UUID>?
        let panel = try ReviewPanelTestHost(ServerEditorView(manager: manager, presentation: presentation) { selected = $0 },
                                            width: 640, height: 515)
        defer { panel.close() }
        try await panel.waitFor("studio.local")
        enter("alex", into: try XCTUnwrap(field("例如 alex", in: panel.view)), in: panel)
        try await panel.waitFor("使用已有连接")
        XCTAssertEqual(panel.buttonEnabled("保存登录"), false)
        try panel.press("使用已有连接")
        XCTAssertEqual(selected, [existing.id])
        XCTAssertEqual(manager.servers.map(\.id), [existing.id])
        XCTAssertNil(manager.servers.first?.skipsAutomaticChecks)
        XCTAssertEqual(manager.credentials, [credential])
    }

    func testPublicSSHDefaultsToAKeyAndReusesOnlyTheSelectedPort() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        let other = Server(name: "另一台 Mac", host: "Studio.example", user: "alex", credentialID: UUID())
        let credential = SSHCredential(id: other.credentialID, serverID: other.id, authentication: .agent)
        try persistence.save(ServerLibrary(servers: [other], credentials: [credential]))
        let store = SSHCredentialStore(storedPassword: { _ in XCTFail(); return nil },
                                       savePassword: { _, _ in XCTFail() }, deletePassword: { _ in XCTFail() })
        let manager = ServerManager(persistence: persistence, credentialStore: store) { _, _, _ in
            XCTFail("Saving a public SSH login must not contact the host")
            throw CancellationError()
        }
        let host = "studio.example"
        XCTAssertEqual(ServerEditorPresentation(macName: "公网", host: host, publicSSHPort: 22).defaultAuthentication, .sshKey)
        var selected: Set<UUID>?
        for reuse in [false, true] {
            let presentation = ServerEditorPresentation(macName: "工作室", host: host, publicSSHPort: 2222)
            let panel = try ReviewPanelTestHost(ServerEditorView(manager: manager, presentation: presentation) { selected = $0 },
                                                width: 640, height: 515)
            defer { panel.close() }
            try await panel.waitFor("SSH 端口 2222")
            let picker = try XCTUnwrap(panel.control(NSSegmentedControl.self))
            XCTAssertEqual(picker.selectedSegment, ServerAuthentication.allCases.firstIndex(of: .sshKey))
            enter("alex", into: try XCTUnwrap(field("例如 alex", in: panel.view)), in: panel)
            if reuse {
                try await panel.waitFor("使用已有连接")
                XCTAssertEqual(panel.buttonEnabled("保存登录"), false)
                try panel.press("使用已有连接")
            } else {
                XCTAssertNil(panel.button("使用已有连接"))
                try panel.press("保存登录")
                try await panel.waitFor("请选择用于登录的 SSH 私钥")
                picker.selectedSegment = try XCTUnwrap(ServerAuthentication.allCases.firstIndex(of: .agent))
                XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
                panel.view.layoutSubtreeIfNeeded()
                try panel.press("保存登录")
            }
            let library = try persistence.loadOrMigrate()
            XCTAssertEqual(library.servers.map(\.port), [22, 2222])
            let saved = try XCTUnwrap(library.servers.last)
            XCTAssertEqual(saved.endpoint, "alex@studio.example:2222")
            XCTAssertEqual(saved.skipsAutomaticChecks, true)
            XCTAssertEqual(manager.credential(for: saved)?.authentication, .agent)
            XCTAssertEqual(selected, [saved.id])
            selected = nil
        }
    }

    func testOnlyAutomaticChecksSkipMacAndRoutesUsingItAsGateway() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        let old = Server(name: "原服务器", host: "old.invalid", user: "alex", credentialID: UUID(), operatingSystem: .macOS)
        try persistence.save(ServerLibrary(servers: [old]))
        XCTAssertFalse(try String(contentsOf: persistence.fileURL, encoding: .utf8).contains("skipsAutomaticChecks"))
        var library = try persistence.loadOrMigrate()
        var mac = try XCTUnwrap(ServerEditorPresentation(macName: "工作室", host: "studio.invalid").macDraft)
        mac.user = "alex"
        let other = Server(name: "经跳板机", host: "remote.invalid", user: "alex", credentialID: UUID(), jumpHostID: mac.id)
        library.servers += [mac, other]
        try persistence.save(library)
        var checked: [String] = []
        let manager = ServerManager(persistence: persistence) { executable, arguments, _ in
            XCTAssertEqual(executable, "/usr/bin/nc")
            checked.append(try XCTUnwrap(arguments.dropLast().last))
            return ProcessResult(status: 1, output: "")
        }
        await manager.bootstrap()
        await manager.refreshAllStatus(automatic: true)
        XCTAssertEqual(checked, [old.host, old.host])
        XCTAssertNil(manager.statuses[mac.id])
        XCTAssertNil(manager.statuses[other.id])
        await manager.refreshStatus(for: mac)
        XCTAssertEqual(checked.last, mac.host)
        XCTAssertEqual(manager.statuses[mac.id]?.availability, .offline)
        checked = []
        await manager.refreshAllStatus()
        XCTAssertEqual(Set(checked), [old.host, mac.host])
        XCTAssertEqual(manager.statuses[other.id]?.availability, .error)
    }
}
