import AppKit
import XCTest
@testable import inchspace

@MainActor
final class PetMailAlertsTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let suite = "PetMailAlertsTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testOnlyOptedInDesktopPetMonitorsMailAndOnlyPreferenceIsSaved() async throws {
        let defaults = try makeDefaults()
        let client = FakeMail()
        let pet = DesktopPetController(defaults: defaults, mailClient: client)
        defer { pet.setEnabled(false) }
        pet.setPageVisible(true)
        pet.setEnabled(true)
        XCTAssertFalse(pet.mailAlerts.isEnabled)
        XCTAssertEqual(pet.mailAlerts.status, .off)
        pet.setEnabled(false)
        pet.mailAlerts.setEnabled(true)
        XCTAssertEqual(pet.mailAlerts.status, .off)
        let initialChecks = await client.checks
        XCTAssertEqual(initialChecks, 0)
        pet.setPageVisible(false)
        pet.setEnabled(true)
        try await waitUntil { pet.mailAlerts.notice != nil }
        XCTAssertEqual(pet.mailAlerts.status, .monitoring)
        pet.setEnabled(false)
        XCTAssertEqual(pet.mailAlerts.status, .off)
        XCTAssertNil(pet.mailAlerts.notice)
        let restored = PetMailAlerts(defaults: defaults, client: client)
        XCTAssertTrue(restored.isEnabled)
        XCTAssertNil(restored.notice)
        restored.setEnabled(false)
        XCTAssertFalse(PetMailAlerts(defaults: defaults, client: client).isEnabled)
    }

    func testDismissAndTimeoutKeepUnreadAndDoNotRedisplayOrReplayHistory() async throws {
        let client = FakeMail()
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client,
                                   pollInterval: .milliseconds(10), displayDuration: .milliseconds(160))
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setPetVisible(false) }
        try await waitUntil { alerts.notice != nil }
        guard case .message(let first) = alerts.notice else { return XCTFail("Missing first mail") }
        XCTAssertEqual(first.id, 2)
        alerts.respond(.dismiss, to: first)
        try await waitUntil { alerts.notice != nil }
        guard case .message(let second) = alerts.notice else { return XCTFail("Missing second mail") }
        XCTAssertEqual(second.id, 3)
        alerts.respond(.trash, to: first)
        XCTAssertEqual(alerts.notice, .message(second))
        try await waitUntil { alerts.notice == nil }
        let count = await client.checks
        try await waitUntil { await client.checks > count }
        XCTAssertNil(alerts.notice)
        let actions = await client.actions
        XCTAssertTrue(actions.isEmpty)
    }

    func testReadAndMoveToTrashAreBoundToTheDisplayedMailAndCannotRunTwice() async throws {
        let client = FakeMail()
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client)
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setPetVisible(false) }
        try await waitUntil { alerts.notice != nil }
        guard case .message(let first) = alerts.notice else { return XCTFail() }
        alerts.respond(.read, to: first)
        alerts.respond(.trash, to: first)
        try await waitUntil { alerts.notice != nil }
        guard case .message(let second) = alerts.notice else { return XCTFail() }
        alerts.respond(.trash, to: second)
        XCTAssertEqual(alerts.confirmation?.subject, .mail(second))
        XCTAssertEqual(alerts.notice, .message(second))
        let pendingActions = await client.actions
        XCTAssertEqual(pendingActions.map(\.0), [.read])
        alerts.respond(.trash, to: second)
        XCTAssertEqual(alerts.confirmation?.subject, .mail(second))
        XCTAssertEqual(alerts.notice, .message(second))
        let repeatedActions = await client.actions
        XCTAssertEqual(repeatedActions.map(\.0), [.read])
        alerts.confirmTrash(second)
        try await waitUntil { await client.actions.count == 2 }
        let actions = await client.actions
        XCTAssertEqual(actions.map(\.0), [.read, .trash])
        XCTAssertEqual(actions.map(\.1), [first, second])
        XCTAssertEqual(actions.map(\.1.accountID), ["personal", "work"])
        XCTAssertNil(alerts.notice)
    }

    func testTrashConfirmationCancelsOnPauseAndDoesNotRunTwice() async throws {
        let store = try makeDefaults()
        let sink = PetAlertSink(defaults: store, factory: { _, _ in nil })
        let client = FakeMail(ids: [2])
        let alerts = PetMailAlerts(defaults: store, client: client, confirmationSink: sink, pollInterval: .seconds(30))
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { alerts.notice != nil }
        guard case .message(let message) = alerts.notice else { return XCTFail() }

        alerts.respond(.trash, to: message)
        XCTAssertEqual(alerts.confirmation?.subject, .mail(message))
        let initialActions = await client.actions
        XCTAssertTrue(initialActions.isEmpty)
        alerts.respond(.trash, to: message)
        XCTAssertEqual(alerts.confirmation?.subject, .mail(message))
        XCTAssertEqual(alerts.notice, .message(message))
        let repeatedActions = await client.actions
        XCTAssertTrue(repeatedActions.isEmpty)
        alerts.cancelTrashConfirmation(message)
        XCTAssertNil(alerts.confirmation)

        alerts.respond(.trash, to: message)
        alerts.setHeld(true)
        XCTAssertNil(alerts.confirmation)
        alerts.setHeld(false)
        XCTAssertEqual(alerts.notice, .message(message))
        let pausedActions = await client.actions
        XCTAssertTrue(pausedActions.isEmpty)

        alerts.respond(.trash, to: message)
        XCTAssertNotNil(alerts.confirmation)
        alerts.confirmTrash(message)
        try await waitUntil { await client.actions.count == 1 }
        alerts.respond(.trash, to: message)
        XCTAssertNil(alerts.confirmation)
        try await Task.sleep(for: .milliseconds(30))
        let actions = await client.actions
        XCTAssertEqual(actions.count, 1)
        XCTAssertNil(alerts.notice)
    }

    func testConfirmedTrashRevalidatesTheSameMessageBeforePerforming() async throws {
        let store = try makeDefaults()
        let sink = PetAlertSink(defaults: store, factory: { _, _ in nil })
        let client = FakeMail(ids: [2])
        let alerts = PetMailAlerts(defaults: store, client: client, confirmationSink: sink, pollInterval: .seconds(30))
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { alerts.notice != nil }
        guard case .message(let message) = alerts.notice else { return XCTFail() }

        alerts.respond(.trash, to: message)
        XCTAssertNotNil(alerts.confirmation)
        await client.markRead(2)
        alerts.confirmTrash(message)
        try await waitUntil { await client.lookups.count >= 2 }
        try await waitUntil { if case .error = alerts.notice { return true }; return false }
        let actions = await client.actions
        XCTAssertTrue(actions.isEmpty)
        let lookups = await client.lookups
        XCTAssertEqual(lookups, [2, 2])
        XCTAssertNil(alerts.confirmation)
    }

    func testMailClosedAndPermissionDeniedRecoverAndUnknownTrashDoesNotRetry() async throws {
        let client = FakeMail(error: .notRunning)
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client,
                                   pollInterval: .milliseconds(10), displayDuration: .milliseconds(200))
        alerts.setPetVisible(true)
        alerts.setEnabled(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { alerts.status == .waitingForMail }
        await client.simulate(.denied)
        try await waitUntil { alerts.status == .denied }
        XCTAssertNil(alerts.notice)
        await client.simulate(.missingTrash)
        try await waitUntil { alerts.notice != nil }
        guard case .message(let first) = alerts.notice else { return XCTFail() }
        alerts.respond(.trash, to: first)
        alerts.confirmTrash(first)
        try await waitUntil { if case .error = alerts.notice { return true }; return false }
        try await waitUntil { if case .message = alerts.notice { return true }; return false }
        let actions = await client.actions
        XCTAssertEqual(actions.count, 1)
        alerts.setEnabled(false)
        XCTAssertNil(alerts.notice)
        XCTAssertEqual(alerts.status, .off)
    }

    func testCapturePausesTimerAndAlreadyReadQueuedMessagesDoNotAppear() async throws {
        let client = FakeMail()
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client,
                                   pollInterval: .milliseconds(10), displayDuration: .milliseconds(150))
        alerts.setCapturing(true)
        alerts.setPetVisible(true)
        alerts.setEnabled(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { await client.checks > 1 }
        XCTAssertNil(alerts.notice)
        alerts.setCapturing(false)
        try await waitUntil { alerts.notice != nil }
        let first = alerts.notice
        alerts.setCapturing(true)
        await client.markRead(3)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(alerts.notice, first)
        alerts.setCapturing(false)
        try await waitUntil { alerts.notice == nil }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(alerts.notice)
        let queried = await client.lookups
        XCTAssertEqual(queried, [1, 2])
    }

    func testTurningOffWhileCheckingDiscardsLateResults() async throws {
        let client = FakeMail(delay: true)
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client)
        alerts.setPetVisible(true)
        alerts.setEnabled(true)
        try await waitUntil { await client.checks == 1 }
        alerts.setEnabled(false)
        await client.resume()
        try await waitUntil { await client.finished }
        await Task.yield()
        XCTAssertNil(alerts.notice)
        XCTAssertEqual(alerts.status, .off)
    }

    func testOneBadHeaderIsRetriedAtMostThreeTimesAndCannotBlockLaterMessages() async throws {
        let client = FakeMail(ids: [2, 3], badHeaders: [2])
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client,
                                   pollInterval: .milliseconds(60), displayDuration: .seconds(1))
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { alerts.notice != nil }
        guard case .message(let valid) = alerts.notice else { return XCTFail() }
        XCTAssertEqual(valid.id, 3)
        XCTAssertEqual(alerts.status, .unavailable)
        alerts.respond(.dismiss, to: valid)
        try await waitUntil { await client.checks >= 6 }
        let queried = await client.lookups
        XCTAssertEqual(queried, [2, 3, 2, 2])
        XCTAssertNil(alerts.notice)
    }

    func testBatchesMergeByAccountAndCannotDeleteOrOpenIndividualMessages() async throws {
        let client = FakeMail(ids: [2, 3, 4, 5])
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client)
        alerts.mergeEnabled = true
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { alerts.notice != nil }
        guard case .summary(let batch) = alerts.notice else { return XCTFail() }
        XCTAssertEqual(batch.account, "iCloud")
        XCTAssertEqual(batch.count, 3)
        alerts.respond(.trash, to: batch)
        XCTAssertEqual(alerts.notice, .summary(batch))
        alerts.respond(.read, to: batch)
        alerts.respond(.read, to: batch)
        try await waitUntil { alerts.notice != nil }
        guard case .message(let other) = alerts.notice else { return XCTFail() }
        XCTAssertEqual(other.account, "Outlook")
        let opens = await client.opens
        let actions = await client.actions
        XCTAssertEqual(opens, 1)
        XCTAssertTrue(actions.isEmpty)
    }

    func testLargeBurstsCollapseEvenWithoutMergingAndHeldBatchesDoNotFetchHeaders() async throws {
        let client = FakeMail(ids: Array(2...41))
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client, pollInterval: .milliseconds(20))
        alerts.mergeEnabled = false
        alerts.setHeld(true)
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { await client.checks > 1 }
        XCTAssertNil(alerts.notice)
        alerts.setHeld(false)
        try await waitUntil { alerts.notice != nil }
        guard case .summary(let batch) = alerts.notice else { return XCTFail() }
        XCTAssertEqual(batch.count, 40)
        alerts.respond(.dismiss, to: batch)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(alerts.notice)
        let lookups = await client.lookups
        XCTAssertTrue(lookups.isEmpty)
    }

    func testOversizedSummaryTracksExternalReadsWhileHeldAndHovered() async throws {
        let client = FakeMail(ids: Array(2...41))
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client, pollInterval: .milliseconds(15))
        var unread = Set<Int>()
        alerts.onUnreadChange = { unread = $0 }
        alerts.setHeld(true)
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { unread.count == 40 }
        await client.markRead(2)
        try await waitUntil { unread.count == 39 }
        alerts.setHeld(false)
        guard case .summary(let batch) = alerts.notice else { return XCTFail() }
        XCTAssertEqual(batch.count, 39)
        alerts.hover(true, notice: .summary(batch))
        await client.markRead(3)
        try await waitUntil { unread.count == 38 }
        guard case .summary(let updated) = alerts.notice else { return XCTFail() }
        XCTAssertEqual(updated.count, 38)
        XCTAssertEqual(updated.id, batch.id)
        XCTAssertTrue(alerts.hovering)
        await client.markAllRead()
        try await waitUntil { unread.isEmpty }
        XCTAssertNil(alerts.notice)
        XCTAssertFalse(alerts.hovering)
        let lookups = await client.lookups
        XCTAssertTrue(lookups.isEmpty)
    }

    func testDismissErrorRequiresExactVisibleTextAndDoesNotRetryAction() async throws {
        let client = FakeMail(error: .missingTrash, ids: [2, 3])
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client)
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { alerts.notice != nil }
        guard case .message(let first) = alerts.notice else { return XCTFail() }
        alerts.respond(.trash, to: first)
        alerts.confirmTrash(first)
        try await waitUntil { alerts.notice != nil }
        guard case .error(let text) = alerts.notice else { return XCTFail() }
        alerts.dismissError("过期")
        alerts.setHeld(true)
        alerts.dismissError(text)
        XCTAssertEqual(alerts.notice, .error(text))
        alerts.setHeld(false)
        alerts.dismissError(text)
        try await waitUntil { alerts.notice != nil }
        guard case .message(let next) = alerts.notice else { return XCTFail() }
        XCTAssertEqual(next.id, 3)
        let actions = await client.actions
        XCTAssertEqual(actions.count, 1)
    }

    func testHoverUrgentAndCapturePreserveNoticeWithoutAllowingHiddenActions() async throws {
        let client = FakeMail(ids: [2])
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client, displayDuration: .milliseconds(120))
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { alerts.notice != nil }
        let current = try XCTUnwrap(alerts.notice)
        guard case .message(let mail) = current else { return XCTFail() }
        alerts.hover(true, notice: current)
        alerts.hover(false, notice: .error("过期"))
        try await Task.sleep(for: .milliseconds(170))
        XCTAssertEqual(alerts.notice, current)
        alerts.setCapturing(true)
        alerts.setHeld(true)
        alerts.setCapturing(false)
        alerts.respond(.trash, to: mail)
        try await Task.sleep(for: .milliseconds(170))
        XCTAssertEqual(alerts.notice, current)
        alerts.setHeld(false)
        try await waitUntil { alerts.notice == nil }
        let actions = await client.actions
        XCTAssertTrue(actions.isEmpty)
    }

    func testErrorHoverPreservesRemainingTimerAndExpiryDoesNotRepeatAction() async throws {
        let client = FakeMail(error: .missingTrash, ids: [2])
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client,
                                   pollInterval: .milliseconds(10), displayDuration: .milliseconds(180))
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { alerts.notice != nil }
        guard case .message(let message) = alerts.notice else { return XCTFail() }
        alerts.respond(.trash, to: message)
        alerts.confirmTrash(message)
        try await waitUntil { if case .error = alerts.notice { return true }; return false }
        let error = try XCTUnwrap(alerts.notice)
        try await Task.sleep(for: .milliseconds(40))
        alerts.hover(true, notice: error)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(alerts.notice, error)
        let afterHover = await client.actions
        XCTAssertEqual(afterHover.count, 1)
        alerts.hover(false, notice: error)
        try await waitUntil { alerts.notice == nil }
        try await Task.sleep(for: .milliseconds(60))
        let afterExpiry = await client.actions
        XCTAssertEqual(afterExpiry.count, 1)
    }

    func testReplayRevalidatesUnreadAndDoesNotRepeatTheTimeoutCallback() async throws {
        let client = FakeMail(ids: [2])
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client, displayDuration: .milliseconds(100))
        var missed: [PetMailAlerts.Notice] = []
        alerts.onTimeout = { missed.append($0) }
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { !missed.isEmpty }
        let item = try XCTUnwrap(missed.first)
        let ok = await alerts.replay(item)
        XCTAssertTrue(ok)
        XCTAssertEqual(alerts.notice, item)
        try await waitUntil { alerts.notice == nil }
        XCTAssertEqual(missed.count, 1)
        await client.markRead(2)
        let stale = await alerts.replay(item)
        XCTAssertFalse(stale)
        XCTAssertNil(alerts.notice)
    }

    func testReadElsewhereRemovesCurrentBubbleAndUnblocksNext() async throws {
        let client = FakeMail(ids: [2, 3])
        let alerts = PetMailAlerts(defaults: try makeDefaults(), client: client, pollInterval: .milliseconds(10))
        alerts.setEnabled(true)
        alerts.setPetVisible(true)
        defer { alerts.setEnabled(false) }
        try await waitUntil { alerts.notice != nil }
        await client.markRead(2)
        try await waitUntil { if case .message(let mail) = alerts.notice { return mail.id == 3 }; return false }
        XCTAssertEqual(alerts.status, .monitoring)
    }
}

private actor FakeMail: PetMailClient {
    private(set) var actions: [(PetMailAction, PetMailMessage)] = []
    private(set) var checks = 0
    private(set) var finished = false
    private var error: PetMailError?
    private let delay: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private let badHeaders: Set<Int>
    private var receivedAt: [Int: Date] = [:]
    private(set) var opens = 0

    init(error: PetMailError? = nil, delay: Bool = false, ids: [Int] = [3, 1, 2, 2], badHeaders: Set<Int> = []) {
        self.error = error
        self.delay = delay
        self.ids = ids
        self.badHeaders = badHeaders
    }

    func simulate(_ failure: PetMailError) { error = failure }
    func resume() { continuation?.resume(); continuation = nil }

    private var ids: [Int]
    private(set) var lookups: [Int] = []

    func markRead(_ id: Int) { ids.removeAll { $0 == id } }
    func markAllRead() { ids.removeAll() }

    func unreadIDs(since: Date) async throws -> [Int]? {
        checks += 1
        if delay { await withCheckedContinuation { continuation = $0 } }
        if let error, error != .missingTrash { throw error }
        finished = true
        return ids
    }

    func header(id: Int) throws -> PetMailMessage {
        lookups.append(id)
        guard ids.contains(id) else { throw PetMailError.missingMessage }
        if badHeaders.contains(id) { throw PetMailError.unavailable }
        if receivedAt[id] == nil { receivedAt[id] = Date() }
        return PetMailMessage(id: id, accountID: id == 3 ? "work" : "personal",
                              account: id == 3 ? "Outlook" : "iCloud", sender: "乙", subject: "通知",
                              receivedAt: id == 1 ? .distantPast : receivedAt[id]!)
    }

    func openMail() async throws { opens += 1 }

    func perform(_ action: PetMailAction, on message: PetMailMessage) throws {
        actions.append((action, message))
        if let error { throw error }
    }
}
