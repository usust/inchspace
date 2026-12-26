import Foundation
import XCTest
@testable import inchspace

@MainActor
final class MacLinkDeviceTests: XCTestCase {
    func testNormalizesOnlyBareHostNamesAndUnambiguousAddresses() {
        for (input, expected) in [(" Studio-M2.LOCAL.\n", "studio-m2.local"), ("Mac.WORK.example", "mac.work.example"),
                                  ("192.168.1.20", "192.168.1.20"), ("[FD00:0:0:0:0:0:0:AB]", "fd00::ab"), ("fd00::ab", "fd00::ab")] {
            XCTAssertEqual(MacLinkAddress.normalizedHost(input), expected, input)
        }
        for host in ["", "smb://mac.local", "vnc://mac.local", "user@mac.local", "mac.local:445", "[fd00::1]:22",
                     "mac.local/data", "mac.local?x", "mac.local#x", "mac.local%2Fdata", "mac local", "mac..local",
                     "-mac.local", "mac-.local", String(repeating: "a", count: 64) + ".local", "localhost", "a.localhost.",
                     "0.0.0.0", "127.0.0.1", "10.1", "0x7f000001", "192.168.1.030", "256.1.1.1", "224.0.0.1",
                     "::", "::1", "::ffff:192.168.1.20", "ff02::1", "fe80::2", "fe80::2%en0"] {
            XCTAssertNil(MacLinkAddress.normalizedHost(host), host)
        }
    }

    func testDeviceUsesOneOptionalShareNameAndTrimsOnlyTheDisplayName() throws {
        let device = try MacLinkDevice(name: "  工作室  ", host: "Studio.local.", share: "项目 文档").validated()
        XCTAssertEqual(device.title, "工作室")
        XCTAssertEqual(device.share, "项目 文档")
        XCTAssertEqual(try MacLinkDevice(host: "Studio.local.").validated().title, "studio.local")
        for share in [".", "..", " 文档", "文档 ", "文档/草稿", "文档\\草稿", "a\nb", "a\u{2028}b", String(repeating: "字", count: 86)] {
            XCTAssertThrowsError(try MacLinkDevice(host: device.host, share: share).validated(), share)
        }
        for name in ["a\nb", "a\u{2029}b", String(repeating: "字", count: 65)] {
            XCTAssertThrowsError(try MacLinkDevice(name: name, host: device.host).validated())
        }
    }

    func testLoginsRequireValidDirectAccountsForTheSameHost() {
        func login(_ host: String = "studio.local", user: String = "alex", port: Int = 22, jump: UUID? = nil) -> Server {
            Server(name: "工作室", host: host, user: user, port: port, credentialID: UUID(), jumpHostID: jump)
        }
        let first = login("Studio.LOCAL."), second = login(user: "user-2", port: 2222)
        let candidates = [first, login("192.168.1.20"), login("studio.local.example"), login(" studio.local"),
                          login(jump: UUID()), login(user: ""), login(user: "a@b"), login(port: 0), login(port: 65536), second]
        XCTAssertEqual(MacLinkDevice(host: "studio.local").logins(in: candidates), [first, second])
        XCTAssertEqual(MacLinkDevice(host: "studio.local", publicSSHPort: 22).logins(in: candidates), [first])
        XCTAssertEqual(MacLinkDevice(host: "STUDIO.local.", publicSSHPort: 2222).logins(in: candidates), [second])
        XCTAssertTrue(MacLinkDevice(host: "studio.local", publicSSHPort: 2200).logins(in: candidates).isEmpty)
        let ipv6 = login("FD00:0:0:0:0:0:0:AB")
        XCTAssertEqual(MacLinkDevice(host: "fd00::ab").logins(in: [login("[fd00::ab]"), ipv6]), [ipv6])
    }

    func testPublicSSHAndLegacyBindingAreMutuallyExclusiveAndValidated() throws {
        for port in [1, 22, 65535] {
            let device = try MacLinkDevice(host: "Studio.example.", share: "旧共享", publicSSHPort: port).validated()
            XCTAssertEqual(device.host, "studio.example")
            XCTAssertEqual(device.publicSSHPort, port)
            XCTAssertTrue(device.share.isEmpty)
        }
        for port in [-1, 0, 65536] {
            XCTAssertThrowsError(try MacLinkDevice(host: "studio.example", publicSSHPort: port).validated())
        }
        let node = "n123456789ABCDEF"
        XCTAssertThrowsError(try MacLinkDevice(host: "100.80.1.20", publicSSHPort: 22, tailnetNodeID: node).validated())
        for host in ["studio.local", "192.168.1.2", "203.0.113.3", "fd00::ab"] {
            let old = try MacLinkDevice(host: host, tailnetNodeID: node).validated()
            XCTAssertTrue(old.requiresMigration)
            XCTAssertFalse(old.allowsSystemSharing)
            XCTAssertTrue(old.logins(in: [Server(name: "工作室", host: host, user: "alex", credentialID: UUID())]).isEmpty)
        }
        for id in ["", "a\nb", "node 2"] {
            XCTAssertThrowsError(try MacLinkDevice(host: "100.80.1.20", tailnetNodeID: id).validated(), id)
        }
    }

    func testLegacyRecordsSurviveSavingMultiplePublicPortsForOneHost() throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = MacLinkDevice(name: "原记录", host: "203.0.113.4", share: "资料")
        let legacy = #"[{"id":"\#(old.id)","name":"原记录","host":"203.0.113.4","share":"资料"}]"#
        try Data(legacy.utf8).write(to: file)
        let store = MacLinkStore(file: file)
        XCTAssertEqual(store.devices, [old])
        XCTAssertFalse(old.allowsSystemSharing)
        let first = MacLinkDevice(host: "studio.example", publicSSHPort: 22)
        var second = MacLinkDevice(host: first.host, publicSSHPort: 2222)
        try store.save(first)
        try store.save(second)
        XCTAssertThrowsError(try store.save(MacLinkDevice(host: "STUDIO.example.", publicSSHPort: 22)))
        second.publicSSHPort = 22
        XCTAssertThrowsError(try store.save(second))
        second.publicSSHPort = 2222
        XCTAssertEqual(MacLinkStore(file: file).devices, [old, first, second])
    }

    func testLegacyBindingReservesItsAddressUntilMigrated() throws {
        let file = temporaryFile()
        let store = MacLinkStore(file: file)
        var peer = MacLinkDevice(host: "100.80.1.20", share: "资料", tailnetNodeID: "n123456789ABCDEF")
        try store.save(peer)
        XCTAssertThrowsError(try store.save(MacLinkDevice(host: "100.80.1.21", tailnetNodeID: peer.tailnetNodeID)))
        XCTAssertThrowsError(try store.save(MacLinkDevice(host: peer.host, tailnetNodeID: "nOther")))
        XCTAssertThrowsError(try store.save(MacLinkDevice(host: peer.host)))
        let lan = MacLinkDevice(host: "100.80.1.22")
        try store.save(lan)
        XCTAssertThrowsError(try store.save(MacLinkDevice(host: lan.host, tailnetNodeID: "nOther")))
        peer.host = "100.80.1.21"
        try store.save(peer)
        XCTAssertEqual(MacLinkStore(file: file).devices, [peer, lan])
    }

    func testLegacyBindingRoundTripsWithoutReusingItsAddressOrLoginUntilManuallyEdited() throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let id = UUID()
        let raw = #"[{"id":"\#(id)","name":"书房","host":"100.80.1.20","share":"资料","tailnetNodeID":"nABC"}]"#
        try Data(raw.utf8).write(to: file)
        let store = MacLinkStore(file: file)
        let old = try XCTUnwrap(store.devices.first)
        XCTAssertTrue(old.requiresMigration)
        let login = Server(name: "书房", host: old.host, user: "alex", credentialID: UUID())
        XCTAssertTrue(old.logins(in: [login]).isEmpty)
        let manual = MacLinkDevice(host: "studio.local")
        try store.save(manual)
        store.reload()
        XCTAssertEqual(store.devices, [old, manual])
        var draft = MacLinkForm(old)
        XCTAssertTrue(draft.host.isEmpty)
        XCTAssertThrowsError(try draft.device())
        draft.route = .publicSSH
        XCTAssertTrue(draft.host.isEmpty)
        XCTAssertThrowsError(try draft.device())
        draft.route = .local
        draft.localHost = "Study.LOCAL."
        let edited = try draft.device()
        XCTAssertFalse(edited.requiresMigration)
        XCTAssertTrue(edited.allowsSystemSharing)
        XCTAssertEqual(edited, MacLinkDevice(id: id, name: "书房", host: "study.local", share: "资料"))
        try store.save(edited)
        XCTAssertEqual(MacLinkStore(file: file).devices, [edited, manual])
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("tailnetNodeID"))
        XCTAssertEqual(MacLinkForm(MacLinkDevice(), internet: true).route, .publicSSH)
    }

    func testLegacyCardExposesOnlyEditAndRemovalWithoutDisplayingAddress() async throws {
        let old = MacLinkDevice(name: "书房", host: "100.80.1.20", tailnetNodeID: "nABC")
        let login = Server(name: "书房", host: old.host, user: "alex", credentialID: UUID())
        var actions: [MacLinkCard.Action] = []
        let card = MacLinkCard(device: old, logins: [login], isLocal: false, opening: false) { actions.append($0) }
        let host = try ReviewPanelTestHost(card, width: 490, height: 210)
        defer { host.close() }
        let text = try await host.waitFor("旧版地址已停用")
        for hidden in [old.host, "复制地址", "添加 Mac 登录", "在访达打开", "远程文件", "屏幕共享"] {
            XCTAssertFalse(text.contains(hidden))
        }
        try host.press("编辑 Mac…")
        try host.press("移除设备…")
        guard actions.count == 2, case .edit = actions.first, case .remove = actions.last else {
            return XCTFail("Only explicit migration or removal should be available")
        }
    }

    func testPrivateDeviceListRoundTripEditDuplicateAndRemoval() throws {
        let file = temporaryFile()
        let store = MacLinkStore(file: file)
        XCTAssertFalse(store.loadFailed)
        XCTAssertTrue(store.devices.isEmpty)
        let draft = MacLinkDevice(name: " 工作室 ", host: "Studio.local.", share: "项目 文档")
        try store.save(draft)
        let saved = try draft.validated()
        XCTAssertEqual(MacLinkStore(file: file).devices, [saved])
        XCTAssertThrowsError(try store.save(MacLinkDevice(host: "STUDIO.local")))
        XCTAssertEqual(store.devices, [saved])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        var edited = saved
        edited.share = "资料"
        try store.save(edited)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(MacLinkStore(file: file).devices, [edited])
        try store.remove(edited)
        store.reload()
        XCTAssertFalse(store.loadFailed)
        XCTAssertTrue(store.devices.isEmpty)
    }

    func testUnreadableOrDuplicateRecordsCannotBeOverwrittenUntilRepaired() throws {
        let file = temporaryFile()
        let store = MacLinkStore(file: file)
        let device = MacLinkDevice(host: "studio.local")
        try store.save(device)
        let original = try Data(contentsOf: file)
        let peer = MacLinkDevice(host: "100.80.1.20", tailnetNodeID: "n123456789ABCDEF")
        let publicSSH = MacLinkDevice(host: "studio.example", publicSSHPort: 2222)
        for damaged in [Data("[".utf8), try JSONEncoder().encode([device, MacLinkDevice(host: "Studio.LOCAL.")]),
                        try JSONEncoder().encode([peer, MacLinkDevice(host: "100.80.1.21", tailnetNodeID: peer.tailnetNodeID)]),
                        try JSONEncoder().encode([publicSSH, MacLinkDevice(host: "Studio.EXAMPLE.", publicSSHPort: 2222)]),
                        try JSONEncoder().encode([MacLinkDevice(host: peer.host, publicSSHPort: 22, tailnetNodeID: peer.tailnetNodeID)]),
                        try JSONEncoder().encode([device, MacLinkDevice(id: device.id, host: "other.local")]),
                        try JSONEncoder().encode([device, MacLinkDevice(host: "bad/path")])] {
            try damaged.write(to: file)
            store.reload()
            XCTAssertTrue(store.loadFailed)
            XCTAssertTrue(store.devices.isEmpty)
            XCTAssertThrowsError(try store.save(device))
            XCTAssertThrowsError(try store.remove(device))
            XCTAssertEqual(try Data(contentsOf: file), damaged)
        }
        try original.write(to: file)
        store.reload()
        XCTAssertFalse(store.loadFailed)
        XCTAssertEqual(store.devices, [device])
    }

    private func temporaryFile() -> URL {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appending(path: "mac-link.json")
    }
}
