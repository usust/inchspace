import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class MacCloudModelTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let preferences: UserDefaults
        let identity: MacCloudIdentity
        let drive: MacCloudDrive
        let peer: MacCloudSession

        init() throws {
            let id = UUID().uuidString
            root = URL(fileURLWithPath: "/private/tmp/MacCloudModel-" + id, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            preferences = try XCTUnwrap(UserDefaults(suiteName: id))
            identity = try MacCloudIdentity()
            let shared = root.appending(path: "Drive")
            drive = MacCloudDrive(root: shared, account: id, privateRoot: root.appending(path: "Mac1"), current: { id })
            let other = MacCloudDrive(root: shared, account: "other", privateRoot: root.appending(path: "Mac2"), current: { "other" })
            peer = MacCloudSession(identity: try MacCloudIdentity(), drive: other, name: "书房的 Mac mini", localHost: "study.local")
        }

        func make() -> MacCloudModel {
            MacCloudModel(defaults: preferences) { [identity, drive] expected in
                if let expected, expected != drive.account { throw MacCloudDrive.changed }
                return (MacCloudSession(identity: identity, drive: drive, name: "办公室"), drive.account)
            }
        }
        func remove() {
            preferences.removePersistentDomain(forName: drive.account)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }

    func testNoAccessBeforeOptInAndSameAccountRestoresAfterRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = fixture.make()
        model.restore()
        XCTAssertFalse(model.connecting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.drive.root.path))
        _ = try await fixture.peer.start()
        let panel = try ReviewPanelTestHost(MacCloudPanel(model: model, browse: { _, _ in XCTFail() },
            share: { _, _ in XCTFail() }, manage: { XCTFail() }, assist: { _ in XCTFail() }), width: 510, height: 485)
        defer { panel.close() }
        try await panel.waitFor("开启我的 Mac")
        try panel.press("开启我的 Mac")
        try await wait { model.snapshot?.peers.count == 1 }
        let peer = try XCTUnwrap(model.snapshot?.peers.first)
        let text = try await panel.waitFor(peer.name)
        XCTAssertTrue(text.contains("共享文件夹…"))
        XCTAssertTrue(text.contains("局域网屏幕共享…"))
        XCTAssertNil(panel.button("浏览文件"))
        let folder = fixture.root.appending(path: "资料")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try await model.share(folder, writable: false, with: peer)
        let advertised = try await fixture.peer.poll()
        let grant = try XCTUnwrap(model.snapshot?.grants.first)
        XCTAssertEqual(advertised.peers.first?.shares, [grant.share])
        model.stop(disable: false)
        let resumed = fixture.make()
        resumed.restore()
        try await wait { resumed.snapshot != nil }
        XCTAssertEqual(resumed.snapshot?.grants.map(\.id), [grant.id])
        XCTAssertEqual(resumed.snapshot?.keys, fixture.identity.keys)
        resumed.revoke(grant)
        try await wait { resumed.snapshot?.grants.isEmpty == true }
        resumed.stop(disable: true)
        let disabled = fixture.make()
        disabled.restore()
        XCTAssertFalse(disabled.enabled)
        XCTAssertFalse(disabled.connecting)
        try await wait { (try? fixture.drive.names().count) == 1 }
        await fixture.peer.stop(withdraw: true)
    }

    func testPeerSharesAppearOnRefreshAndActionsTargetTheRightMac() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = fixture.make()
        model.enable()
        defer { model.stop(disable: false) }
        try await wait { model.enabled }
        XCTAssertTrue(try XCTUnwrap(model.snapshot).peers.isEmpty)
        let discovered = try await fixture.peer.start()
        let folder = fixture.root.appending(path: "项目文档")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let updated = try await fixture.peer.share(folder, writable: true, with: XCTUnwrap(discovered.peers.first))
        let share = try XCTUnwrap(updated.grants.first).share
        model.refresh()
        try await wait { model.snapshot?.peers.first?.shares == [share] }
        var actions = [String]()
        let panel = try ReviewPanelTestHost(MacCloudPanel(model: model, browse: { peer, folder in
            actions.append(peer.id)
            XCTAssertEqual(folder, share)
        }, share: { _, _ in XCTFail() }, manage: { actions.append("settings") }, assist: { actions.append($0.localHost ?? "") }),
            width: 500, height: 465)
        defer { panel.close() }
        try await panel.waitFor("浏览文件")
        try panel.press("浏览文件")
        try panel.press("局域网屏幕共享…")
        try panel.press("共享设置…")
        XCTAssertEqual(actions, [updated.keys.id, "study.local", "settings"])
        XCTAssertLessThanOrEqual(panel.view.fittingSize.width, 500)
        await fixture.peer.stop(withdraw: false)
    }

    func testOpaqueAccountBindingUsesEqualityAcrossLaunchesAndIsLocal() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = fixture.drive.privateRoot
        let first = try MacCloudDrive.binding(for: NSString(string: "first"), in: root, expected: nil)
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(try MacCloudDrive.binding(for: NSString(string: "first"), in: root, expected: first), first)
        XCTAssertThrowsError(try MacCloudDrive.binding(for: NSString(string: "other"), in: root, expected: first))
        let other = try MacCloudDrive.binding(for: NSString(string: "other"), in: root, expected: nil)
        XCTAssertNotEqual(other, first)
        XCTAssertEqual(try MacCloudDrive.binding(for: NSString(string: "first"), in: root, expected: nil), first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.drive.root.path))
    }

    func testRestoresWhenDriveBecomesAvailableAfterLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let initial = fixture.make()
        initial.enable()
        try await wait { initial.enabled }
        initial.stop(disable: false)
        let ready = fixture.root.appending(path: "ready")
        let restored = MacCloudModel(defaults: fixture.preferences, retryDelay: .milliseconds(60)) {
            [drive = fixture.drive, identity = fixture.identity] expected in
            XCTAssertEqual(expected, drive.account)
            guard FileManager.default.fileExists(atPath: ready.path) else { throw MacCloudDrive.unavailable }
            return (MacCloudSession(identity: identity, drive: drive, name: "办公室"), drive.account)
        }
        restored.restore()
        defer { restored.stop(disable: true) }
        try await wait { restored.message != nil }
        XCTAssertNil(restored.snapshot)
        try Data().write(to: ready)
        try await wait { restored.snapshot?.keys == fixture.identity.keys }
        XCTAssertNil(restored.message)
    }

    func testFirstEnableFailureDoesNotSilentlyOptInOrFallBackToAnotherAccount() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = MacCloudModel(defaults: fixture.preferences) { _ in throw MacCloudDrive.unavailable }
        model.enable()
        try await wait { model.message != nil }
        XCTAssertFalse(model.enabled)
        let afterFailure = fixture.make()
        afterFailure.restore()
        XCTAssertFalse(afterFailure.connecting)
        afterFailure.enable()
        try await wait { afterFailure.enabled }
        afterFailure.stop(disable: false)
        let switched = MacCloudModel(defaults: fixture.preferences) { [expected = fixture.drive.account] bound in
            XCTAssertEqual(bound, expected)
            throw MacCloudDrive.changed
        }
        switched.restore()
        try await wait { switched.message != nil }
        XCTAssertNil(switched.snapshot)
        XCTAssertEqual(switched.message, MacCloudDrive.changed.message)
        switched.stop(disable: true)
    }

    func testIdleBackoffAndWatcherFallbackBounds() {
        XCTAssertEqual(MacCloudModel.pollDelaySeconds(exponent: 0, fast: false,
                                                      directoryEventsActive: true), 3)
        XCTAssertEqual(MacCloudModel.pollDelaySeconds(exponent: 1, fast: false,
                                                      directoryEventsActive: true), 6)
        XCTAssertEqual(MacCloudModel.pollDelaySeconds(exponent: 2, fast: false,
                                                      directoryEventsActive: true), 12)
        XCTAssertEqual(MacCloudModel.pollDelaySeconds(exponent: 3, fast: false,
                                                      directoryEventsActive: true), 24)
        XCTAssertEqual(MacCloudModel.pollDelaySeconds(exponent: 4, fast: false,
                                                      directoryEventsActive: true), 48)
        XCTAssertEqual(MacCloudModel.pollDelaySeconds(exponent: 5, fast: false,
                                                      directoryEventsActive: true), 60)
        XCTAssertEqual(MacCloudModel.pollDelaySeconds(exponent: 5, fast: false,
                                                      directoryEventsActive: false), 15)
        XCTAssertEqual(MacCloudModel.pollDelaySeconds(exponent: 5, fast: true,
                                                      directoryEventsActive: false), 3)
    }

    func testActivationWakesIdleLoopAndNewPeerAppearsWithoutManualRefresh() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = fixture.make()
        model.enable()
        defer { model.stop(disable: false) }
        try await wait { model.enabled && model.snapshot != nil }
        try await Task.sleep(for: .milliseconds(80))
        _ = try await fixture.peer.start()
        let started = ContinuousClock.now
        model.applicationBecameActive()
        try await wait { model.snapshot?.peers.count == 1 }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        await fixture.peer.stop(withdraw: false)
    }

    func testTransientPollFailureKeepsSnapshotAndRecoversWithoutDisabling() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = fixture.make()
        model.enable()
        defer { model.stop(disable: false) }
        try await wait { model.snapshot != nil }
        _ = try await fixture.peer.start()
        model.refresh()
        try await wait { model.snapshot?.peers.count == 1 }
        let backup = fixture.root.appending(path: "Drive.backup")
        try FileManager.default.moveItem(at: fixture.drive.root, to: backup)
        try Data([1]).write(to: fixture.drive.root)
        model.refresh()
        try await wait { model.syncFailure != nil }
        XCTAssertNil(model.message)
        XCTAssertTrue(model.enabled)
        XCTAssertEqual(model.snapshot?.peers.count, 1)
        try FileManager.default.removeItem(at: fixture.drive.root)
        try FileManager.default.moveItem(at: backup, to: fixture.drive.root)
        model.refresh()
        try await wait { model.syncFailure == nil }
        XCTAssertNotNil(model.snapshot)
        await fixture.peer.stop(withdraw: false)
    }
}
