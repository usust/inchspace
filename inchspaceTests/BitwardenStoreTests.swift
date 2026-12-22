import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class BitwardenStoreTests: XCTestCase {
    private final class Fixture: BitwardenVault {
        let configuration = BitwardenLoginConfiguration(executable: URL(filePath: "/unused"), environment: [:])
        let demo = BitwardenAccount(email: "user@example.test", server: "https://example.test")
        let first = BitwardenLogin(id: UUID(), name: "Demo", username: "user", host: "example.test", revision: "1", restricted: false)
        let other = BitwardenLogin(id: UUID(), name: "Other", username: "user", host: nil, revision: "1", restricted: true)
        var installed = true
        var signedIn = true
        var active = true
        var granted = true
        var approvals = 0
        var unlocks = 0
        var locks = 0
        var searches = 0
        var reads: [UUID] = []
        var onSync: (() -> Void)?
        var onRead: (() async -> Void)?
        var onApproval: (() -> Void)?

        func account() throws -> BitwardenAccount? {
            guard installed else { throw BitwardenError.notInstalled }
            return signedIn ? demo : nil
        }
        func prepareLogin(server: String) -> BitwardenLoginConfiguration { configuration }
        func unlock(_ masterPassword: String) throws {
            unlocks += 1
            guard masterPassword == "fixture" else { throw BitwardenError.unlock }
        }
        func lock() { locks += 1 }
        func logout() { signedIn = false }
        func sync() { onSync?() }
        func search(_ query: String) throws -> [BitwardenLogin] {
            searches += 1
            switch query {
            case "expired": throw BitwardenError.locked
            case "both": return [first, other]
            case "demo": return [first]
            default: return []
            }
        }
        func password(for item: BitwardenLogin) async throws -> String {
            reads.append(item.id)
            await onRead?()
            return " dummy test value "
        }
    }

    private let fixture = Fixture()

    private func makeStore(board: NSPasteboard? = nil, reveal: Duration = .seconds(15)) -> BitwardenStore {
        let pasteboard = board ?? .withUniqueName()
        if board == nil { addTeardownBlock { pasteboard.releaseGlobally() } }
        let auth = BitwardenDeviceAuth { [fixture] _ in
            fixture.approvals += 1
            fixture.onApproval?()
            return fixture.granted
        }
        return BitwardenStore(vault: fixture, auth: auth, clipboard: BitwardenClipboard(board: pasteboard),
                              revealLimit: reveal, isActive: { [fixture] in fixture.active })
    }

    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func unlock(_ store: BitwardenStore) async throws {
        store.checkAccount()
        try await waitFor { store.phase == .locked }
        store.masterPassword = "fixture"
        store.unlock()
        XCTAssertTrue(store.masterPassword.isEmpty)
        try await waitFor { store.phase == .ready }
    }

    private func find(_ store: BitwardenStore, query: String = "demo") async throws {
        store.query = query
        store.search()
        try await waitFor { store.activity == nil }
    }

    func testPanelCannotBePresentedTwice() {
        let panel = BitwardenPanel()
        let opener: any BitwardenPanelOpening = panel
        XCTAssertTrue(opener.openBitwarden())
        XCTAssertTrue(panel.isPresented)
        XCTAssertFalse(opener.openBitwarden())
        panel.isPresented = false
        XCTAssertTrue(opener.openBitwarden())
    }

    func testMCPContractRejectsInputAndRequiresLocalApproval() async throws {
        let tool = BitwardenMCPTool()
        let definition = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(tool)) as? [String: Any])
        XCTAssertEqual(definition["name"] as? String, AIChatTool.openBitwarden.rawValue)
        let schema = try XCTUnwrap(definition["inputSchema"] as? [String: Any])
        XCTAssertEqual(schema["type"] as? String, "object")
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
        XCTAssertEqual((schema["properties"] as? [String: Any])?.isEmpty, true)

        let panel = BitwardenPanel()
        for invalid in ["null", "[]", #"{"query":"example"}"#, #"{"approved":true}"#] {
            do {
                _ = try await tool.call(arguments: Data(invalid.utf8), requestApproval: { XCTFail(); return true }, presenter: panel)
                XCTFail("Unexpected call with arguments")
            } catch BitwardenMCPTool.Failure.invalidArguments {}
        }
        do {
            _ = try await tool.call(arguments: nil, requestApproval: { false }, presenter: panel)
            XCTFail("Unexpected call without approval")
        } catch BitwardenMCPTool.Failure.denied {}
        XCTAssertFalse(panel.isPresented)
        let result = try await tool.call(arguments: Data("{}".utf8), requestApproval: { true }, presenter: panel)
        XCTAssertTrue(panel.isPresented)
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: [[String: String]]])
        XCTAssertEqual(output, ["content": [["type": "text", "text": BitwardenPanel.acknowledgement]]])
    }

    func testInstallationLoginCancellationAndExplicitUnlockAfterLogin() async throws {
        let store = makeStore()
        fixture.installed = false
        fixture.signedIn = false
        store.checkAccount()
        try await waitFor { store.phase == .missing }
        fixture.installed = true
        store.checkAccount()
        try await waitFor { store.phase == .signedOut }
        store.beginLogin(server: fixture.demo.server)
        try await waitFor { store.phase == .signingIn(self.fixture.configuration) }
        store.lock()
        store.finishLogin(success: true)
        XCTAssertEqual(store.phase, .signedOut)
        store.beginLogin(server: fixture.demo.server)
        try await waitFor { store.phase == .signingIn(self.fixture.configuration) }
        store.finishLogin(success: false)
        XCTAssertEqual(store.error, .login)
        store.beginLogin(server: fixture.demo.server)
        try await waitFor { store.phase == .signingIn(self.fixture.configuration) }
        fixture.signedIn = true
        store.finishLogin(success: true)
        try await waitFor { store.phase == .locked }
        XCTAssertEqual(store.account, fixture.demo)
        XCTAssertEqual(fixture.unlocks, 0)
        store.masterPassword = "incorrect"
        store.unlock()
        try await waitFor { store.error == .unlock }
        XCTAssertTrue(store.masterPassword.isEmpty)
        XCTAssertEqual(store.phase, .locked)
        store.logout()
        try await waitFor { store.phase == .signedOut }
        XCTAssertNil(store.account)
    }

    func testExplicitSearchRestrictedItemDeniedAuthAndSingleSelection() async throws {
        let store = makeStore()
        defer { store.lock() }
        try await unlock(store)
        store.query = "   "
        store.search()
        XCTAssertFalse(store.canSearch)
        XCTAssertEqual(fixture.searches, 0)
        try await find(store, query: "none")
        XCTAssertEqual(store.results, [])
        try await find(store, query: "both")
        XCTAssertNil(store.selected)
        store.select(fixture.other.id)
        store.access(.reveal)
        XCTAssertEqual(store.error, .restricted)
        XCTAssertEqual(fixture.approvals, 0)
        try await find(store)
        XCTAssertEqual(store.selected, fixture.first)
        fixture.granted = false
        store.access(.reveal)
        store.access(.copy)
        try await waitFor { store.error == .authentication }
        XCTAssertNil(store.revealed)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertEqual(fixture.approvals, 1)
    }

    func testRevealHidesAutomaticallyAndCopyNeedsANewApproval() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = makeStore(board: board, reveal: .milliseconds(80))
        defer { store.lock() }
        try await unlock(store)
        try await find(store)
        store.access(.reveal)
        try await waitFor { store.revealed == " dummy test value " }
        XCTAssertNil(board.string(forType: .string))
        try await waitFor { store.revealed == nil }
        store.access(.copy)
        try await waitFor { store.notice != nil }
        XCTAssertEqual(board.string(forType: .string), " dummy test value ")
        XCTAssertNil(store.revealed)
        XCTAssertEqual(fixture.approvals, 2)
        XCTAssertEqual(fixture.reads, [fixture.first.id, fixture.first.id])
        store.lock()
        XCTAssertNil(board.string(forType: .string))
    }

    func testInactiveWindowBlocksReadingAndDiscardsLateResults() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = makeStore(board: board)
        defer { store.lock() }
        try await unlock(store)
        try await find(store)
        fixture.active = false
        store.access(.reveal)
        XCTAssertEqual(fixture.approvals, 0)
        fixture.active = true
        fixture.onApproval = { [weak fixture] in fixture?.active = false }
        store.access(.copy)
        try await waitFor { store.error == .authentication }
        XCTAssertTrue(fixture.reads.isEmpty)
        fixture.active = true
        fixture.onApproval = nil
        fixture.onRead = { [weak fixture] in fixture?.active = false }
        store.access(.copy)
        try await waitFor { store.activity == nil }
        XCTAssertNil(board.string(forType: .string))
        XCTAssertNil(store.revealed)
        XCTAssertEqual(fixture.reads, [fixture.first.id])
    }

    func testChangedSelectionAndLockDuringReadCannotRevealOrCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = makeStore(board: board)
        try await unlock(store)
        try await find(store)
        fixture.onRead = { [weak store] in store?.query = "other" }
        store.access(.reveal)
        try await waitFor { store.error == .changed }
        XCTAssertNil(store.revealed)
        XCTAssertNil(store.selected)
        try await find(store)
        fixture.onRead = { [weak store] in store?.lock() }
        store.access(.copy)
        try await waitFor { store.phase == .locked }
        XCTAssertTrue(store.query.isEmpty)
        XCTAssertNil(store.results)
        XCTAssertNil(store.selected)
        XCTAssertNil(store.revealed)
        XCTAssertNil(store.notice)
        XCTAssertNil(board.string(forType: .string))
    }

    func testSwitchingAwayAndBackDuringReadDiscardsTheResult() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = makeStore(board: board)
        defer { store.lock() }
        try await unlock(store)
        try await find(store)
        fixture.onRead = { [weak store] in store?.resignFocus() }
        for action in [BitwardenStore.Access.copy, .reveal] {
            store.access(action)
            try await waitFor { store.activity == nil }
            XCTAssertEqual(store.error, .authentication)
            XCTAssertNil(store.revealed)
            XCTAssertNil(board.string(forType: .string))
        }
        XCTAssertEqual(fixture.reads.count, 2)
    }

    func testSyncThenSearchUsesTheApprovedSiteAndCancelsIfTheCardCloses() async throws {
        let store = makeStore()
        defer { store.lock() }
        try await unlock(store)
        var synced = false
        fixture.onSync = { [fixture] in
            XCTAssertEqual(fixture.searches, 0)
            synced = true
        }
        store.search(for: "demo", syncFirst: true)
        try await waitFor { store.activity == nil }
        XCTAssertTrue(synced)
        XCTAssertEqual(store.results, [fixture.first])
        XCTAssertEqual(fixture.searches, 1)
        fixture.onSync = { [weak store] in store?.clearTransientState() }
        store.search(for: "both", syncFirst: true)
        try await waitFor { store.activity == nil }
        XCTAssertEqual(fixture.searches, 1)
        XCTAssertNil(store.results)
        XCTAssertTrue(store.query.isEmpty)
        XCTAssertEqual(store.phase, .ready)
    }

    func testSyncRefreshesQueryWithoutPasswordReadAndExpiryLocks() async throws {
        let store = makeStore()
        try await unlock(store)
        try await find(store)
        store.access(.reveal)
        try await waitFor { store.revealed != nil }
        store.resignFocus()
        XCTAssertNil(store.revealed)
        store.sync()
        try await waitFor { store.notice != nil }
        XCTAssertEqual(store.selected, fixture.first)
        XCTAssertEqual(store.results, [fixture.first])
        XCTAssertEqual(fixture.searches, 2)
        XCTAssertNil(store.revealed)
        XCTAssertEqual(fixture.reads.count, 1)
        try await find(store, query: "expired")
        XCTAssertEqual(store.error, .locked)
        XCTAssertEqual(store.phase, .locked)
        XCTAssertNil(store.unlockID)
        XCTAssertTrue(store.query.isEmpty)
        XCTAssertEqual(fixture.locks, 1)
    }

    func testSyncSkipsUnsubmittedTextAndChangedQuery() async throws {
        let store = makeStore()
        defer { store.lock() }
        try await unlock(store)
        store.query = "demo"
        store.sync()
        try await waitFor { store.activity == nil }
        XCTAssertEqual(fixture.searches, 0)
        try await find(store, query: "absent")
        XCTAssertEqual(store.results, [])
        fixture.onSync = { [weak store] in store?.query = "both" }
        store.sync()
        try await waitFor { store.activity == nil }
        XCTAssertNil(store.results)
        XCTAssertEqual(fixture.searches, 1)
        XCTAssertTrue(fixture.reads.isEmpty)
    }

    func testLeavingThePageClearsLocalFieldsButKeepsTheSessionUntilManualLock() async throws {
        let store = makeStore()
        XCTAssertNil(store.unlockID)
        try await unlock(store)
        let initialUnlock = try XCTUnwrap(store.unlockID)
        try await find(store)
        store.access(.reveal)
        try await waitFor { store.revealed != nil }
        store.clearTransientState()
        XCTAssertNil(store.revealed)
        XCTAssertNil(store.selected)
        XCTAssertNil(store.results)
        XCTAssertTrue(store.query.isEmpty)
        XCTAssertEqual(store.phase, .ready)
        XCTAssertEqual(store.unlockID, initialUnlock)
        XCTAssertEqual(fixture.locks, 0)
        try await find(store)
        XCTAssertEqual(store.selected, fixture.first)
        XCTAssertEqual(fixture.unlocks, 1)
        store.lock()
        XCTAssertEqual(store.phase, .locked)
        XCTAssertNil(store.unlockID)
        XCTAssertEqual(fixture.locks, 1)
        store.masterPassword = "unfinished"
        store.clearTransientState()
        XCTAssertTrue(store.masterPassword.isEmpty)
        try await unlock(store)
        XCTAssertNotEqual(try XCTUnwrap(store.unlockID), initialUnlock)
        store.lock()
    }

    func testNavigationCancelsPendingAuthenticationAndDiscardsLateReads() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = makeStore(board: board)
        defer { store.lock() }
        try await unlock(store)
        try await find(store)
        fixture.onApproval = { [weak store] in store?.clearTransientState() }
        store.access(.reveal)
        try await waitFor { store.activity == nil }
        XCTAssertTrue(fixture.reads.isEmpty)
        fixture.onApproval = nil
        fixture.onRead = { [weak store] in store?.clearTransientState() }
        for action in [BitwardenStore.Access.reveal, .copy] {
            try await find(store)
            store.access(action)
            try await waitFor { store.activity == nil }
            XCTAssertNil(store.revealed)
            XCTAssertNil(store.notice)
            XCTAssertNil(store.error)
            XCTAssertNil(board.string(forType: .string))
            XCTAssertEqual(store.phase, .ready)
        }
        XCTAssertEqual(fixture.reads.count, 2)
        XCTAssertEqual(fixture.locks, 0)
    }

    func testUsernameCopyRequiresACurrentResultAndUsesTheProtectedClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = makeStore(board: board)
        try await unlock(store)
        try await find(store)
        store.copyUsername(for: fixture.other)
        XCTAssertNil(board.string(forType: .string))
        fixture.active = false
        store.copyUsername(for: fixture.first)
        XCTAssertNil(board.string(forType: .string))
        fixture.active = true
        store.copyUsername(for: fixture.first)
        XCTAssertEqual(board.string(forType: .string), fixture.first.username)
        let item = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertTrue(item.types.contains(.init("org.nspasteboard.ConcealedType")))
        XCTAssertTrue(item.types.contains(.init("org.nspasteboard.TransientType")))
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertEqual(fixture.approvals, 0)
        store.clearTransientState()
        XCTAssertEqual(board.string(forType: .string), fixture.first.username)
        store.lock()
        XCTAssertNil(board.string(forType: .string))
    }

    func testSleepClearsTransientDataAndOwnedClipboardWithoutLockingTheVault() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = makeStore(board: board)
        defer { store.lock() }
        try await unlock(store)
        try await find(store)
        store.access(.copy)
        try await waitFor { store.notice != nil }
        XCTAssertNotNil(board.string(forType: .string))
        store.access(.reveal)
        try await waitFor { store.revealed != nil }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertNil(store.revealed)
        XCTAssertNil(store.results)
        XCTAssertNil(board.string(forType: .string))
        XCTAssertEqual(store.phase, .ready)
        XCTAssertEqual(fixture.locks, 0)
    }

    private func hostWindow(for store: BitwardenStore, inSheet: Bool) async throws -> NSWindow {
        let host = NSHostingView(rootView: BitwardenView(inSheet: inSheet, store: store))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await waitFor { store.window === window }
        return window
    }

    func testEndingLogoutConfirmationDoesNotCancelLogout() async throws {
        let store = makeStore()
        store.checkAccount()
        try await waitFor { store.phase == .locked }
        let window = try await hostWindow(for: store, inSheet: false)
        defer { window.close() }
        store.logout()
        // A child alert can finish after its button action has scheduled the CLI task.
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: window)
        try await waitFor { store.activity == nil }
        XCTAssertEqual(store.phase, .signedOut)
        XCTAssertFalse(fixture.signedIn)
    }

    func testMinimizingHidesPasswordsAndClosingTheSheetKeepsTheSessionAndTimedCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = makeStore(board: board)
        defer { store.lock() }
        try await unlock(store)
        try await find(store)
        let window = try await hostWindow(for: store, inSheet: true)
        defer { window.close() }
        XCTAssertEqual(window.contentView?.bounds.size, NSSize(width: 720, height: 480))
        store.access(.copy)
        try await waitFor { store.notice != nil }
        store.access(.reveal)
        try await waitFor { store.revealed != nil }
        NotificationCenter.default.post(name: NSWindow.willMiniaturizeNotification, object: window)
        XCTAssertNil(store.revealed)
        XCTAssertEqual(store.phase, .ready)
        XCTAssertNotNil(board.string(forType: .string))
        window.contentView = nil
        try await waitFor { store.window == nil }
        XCTAssertNil(store.results)
        XCTAssertNotNil(board.string(forType: .string))
        XCTAssertEqual(store.phase, .ready)
        XCTAssertEqual(fixture.locks, 0)
    }

    func testLateDismissalDoesNotClearTheNewHostsResults() async throws {
        let store = makeStore()
        defer { store.lock() }
        try await unlock(store)
        let first = try await hostWindow(for: store, inSheet: false)
        defer { first.close() }
        try await find(store)
        let second = try await hostWindow(for: store, inSheet: true)
        defer { second.close() }
        XCTAssertNil(store.results)
        try await find(store, query: "both")
        first.contentView = nil
        XCTAssertTrue(store.window === second)
        XCTAssertEqual(store.results, [fixture.first, fixture.other])
        XCTAssertEqual(fixture.unlocks, 1)
        XCTAssertEqual(fixture.locks, 0)
    }
}
