import Combine
import Foundation

nonisolated struct PetMailMessage: Equatable, Sendable {
    let id: Int
    let accountID: String
    let account: String
    let sender: String
    let subject: String
    var receivedAt: Date = .now
}

/// A summary intentionally carries no actionable Mail identifiers.
nonisolated struct PetMailSummary: Equatable, Sendable {
    let id: UUID
    let account: String
    let count: Int

    init(id: UUID = UUID(), account: String, count: Int) {
        self.id = id
        self.account = account
        self.count = count
    }
}

nonisolated enum PetMailAction: Sendable { case dismiss, read, trash }
nonisolated enum PetMailError: Error { case notRunning, denied, missingMessage, missingTrash, unavailable }

nonisolated protocol PetMailClient: Sendable {
    /// nil skips an unchanged inbox. An empty list means there are no recent unread messages.
    func unreadIDs(since: Date) async throws -> [Int]?
    func header(id: Int) async throws -> PetMailMessage
    func perform(_ action: PetMailAction, on message: PetMailMessage) async throws
    func openMail() async throws
}

extension PetMailClient {
    nonisolated func openMail() async throws { throw PetMailError.unavailable }
}

/// Keep message content in memory. Mail owns the messages and all read state.
@MainActor
final class PetMailAlerts: ObservableObject {
    enum Status { case off, checking, waitingForMail, monitoring, denied, unavailable }
    enum Notice: Equatable { case message(PetMailMessage), summary(PetMailSummary), error(String) }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var status: Status = .off
    @Published private(set) var notice: Notice?
    var confirmation: PetDestructiveConfirmation? { confirmationSink.confirmation }
    var onTimeout: ((Notice) -> Void)?
    var onHoverChange: ((Bool) -> Void)?
    var onUnreadChange: ((Set<Int>) -> Void)?
    var mergeEnabled = false

    private static let preference = "desktopPet.mailAlerts"
    private static let queueLimit = 16
    private let defaults: UserDefaults
    private let client: any PetMailClient
    private let confirmationSink: PetAlertSink
    private let pollInterval: Duration
    private var displayDuration: Duration
    private var remaining: Duration = .zero
    private var deadline: ContinuousClock.Instant?
    private var petVisible = false
    private var capturing = false
    private var held = false
    private(set) var hovering = false {
        didSet { if oldValue != hovering { onHoverChange?(hovering) } }
    }
    private var paused: Bool { capturing || held }
    private var active: Bool { isEnabled && petVisible }
    private var pollTask: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var pending: [Int] = []
    private var retries: [Int: Int] = [:]
    private var deferred = Set<Int>()
    /// One aggregate outside the action queue. IDs let later polls subtract mail read elsewhere
    /// without fetching any headers or exposing individual actions.
    private var overflow = Set<Int>()
    private var visibleIDs = Set<Int>()
    private var replaying = false
    private var start = Date()

    init(defaults: UserDefaults, client: any PetMailClient = AppleMailClient(),
         confirmationSink: PetAlertSink? = nil,
         pollInterval: Duration = .seconds(8), displayDuration: Duration = .seconds(8)) {
        self.defaults = defaults
        self.client = client
        self.confirmationSink = confirmationSink ?? PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        self.pollInterval = pollInterval
        self.displayDuration = displayDuration
        isEnabled = defaults.bool(forKey: Self.preference)
    }

    deinit {
        pollTask?.cancel()
        work?.cancel()
        timer?.cancel()
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.preference)
        updateMonitoring()
    }

    func setPetVisible(_ visible: Bool) {
        petVisible = visible
        updateMonitoring()
    }

    func setDuration(seconds: Int) {
        displayDuration = .seconds(seconds)
        remaining = displayDuration
        deadline = nil
        scheduleDismissal()
    }

    func setCapturing(_ value: Bool) {
        guard value != capturing else { return }
        capturing = value
        pauseChanged()
    }

    func setHeld(_ value: Bool) {
        guard value != held else { return }
        held = value
        pauseChanged()
    }

    private func pauseChanged() {
        if paused {
            hovering = false
            cancelConfirmation()
        }
        scheduleDismissal()
        if !paused { showNext() }
    }

    func hover(_ inside: Bool, notice: Notice) {
        guard !paused, self.notice == notice, hovering != inside else { return }
        hovering = inside
        scheduleDismissal()
    }

    private func updateMonitoring() {
        guard active else {
            pollTask?.cancel()
            pollTask = nil
            work?.cancel()
            work = nil
            pending.removeAll()
            retries.removeAll()
            deferred.removeAll()
            overflow.removeAll()
            clearNotice()
            status = .off
            return
        }
        guard pollTask == nil else { return }
        status = .checking
        start = Date()
        pollTask = Task { [weak self, client, pollInterval, start] in
            // Allow an hour for delayed sync and preserve the last successful check across sleep.
            var seen: [Int: Date] = [:]
            var since = start
            while !Task.isCancelled {
                let now = Date()
                var delay = pollInterval
                do {
                    let ids = try await client.unreadIDs(since: since)
                    guard !Task.isCancelled, let self else { return }
                    deferred.removeAll()
                    if let ids {
                        let unread = Set(ids)
                        seen = seen.filter { $0.value >= since }
                        let new = unread.filter { seen[$0] == nil }
                        for id in new { seen[id] = now }
                        receive(new, unread: unread)
                        onUnreadChange?(unread)
                        since = max(start, now.addingTimeInterval(-3600))
                    }
                    if retries.isEmpty, status != .monitoring { status = .monitoring }
                    showNext()
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    report(error)
                    if status == .unavailable { delay = pollInterval * 4 }
                }
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    private func report(_ error: Error) {
        let next: Status = switch error {
        case PetMailError.notRunning: .waitingForMail
        case PetMailError.denied: .denied
        default: .unavailable
        }
        if status != next { status = next }
    }

    private func receive(_ arrivals: Set<Int>, unread: Set<Int>) {
        pending.removeAll { !unread.contains($0) }
        retries = retries.filter { unread.contains($0.key) }
        overflow.formIntersection(unread)
        if !overflow.isEmpty || pending.count + arrivals.count > Self.queueLimit {
            overflow.formUnion(pending)
            overflow.formUnion(arrivals)
            pending.removeAll()
            retries.removeAll()
        } else {
            pending.append(contentsOf: arrivals.sorted())
        }
        // A message read or moved on another device no longer has a valid action.
        if !visibleIDs.isEmpty {
            visibleIDs.formIntersection(unread)
            if visibleIDs.isEmpty { clearNotice() }
            else if case .summary(let summary) = notice, summary.count != visibleIDs.count {
                notice = .summary(.init(id: summary.id, account: summary.account, count: visibleIDs.count))
                scheduleDismissal()
            }
        }
    }

    private func showNext() {
        guard active, !paused, work == nil, notice == nil else { return }
        if !overflow.isEmpty {
            let ids = overflow
            overflow.removeAll()
            show(.summary(.init(account: "所有账户", count: ids.count)), ids: ids)
            return
        }
        let available = pending.filter { !deferred.contains($0) }
        guard let first = available.first else { return }
        let candidates = mergeEnabled ? available : [first]
        work = Task { [weak self, client] in
            // Group by account ID, not the editable account label. Never let one failed
            // header monopolise the queue. A failed lookup can retry only on a later poll.
            var messages = [PetMailMessage]()
            for id in candidates {
                guard !Task.isCancelled, let self, !paused, pending.contains(id) else { break }
                do {
                    let message = try await client.header(id: id)
                    guard !Task.isCancelled, pending.contains(id) else { continue }
                    retries[id] = nil
                    if message.id == id, message.receivedAt > start { messages.append(message) }
                    else { pending.removeAll { $0 == id } }
                } catch {
                    guard !Task.isCancelled, pending.contains(id) else { continue }
                    if case PetMailError.missingMessage = error {
                        pending.removeAll { $0 == id }
                        retries[id] = nil
                    } else {
                        report(error)
                        if status == .waitingForMail || status == .denied {
                            deferred.formUnion(pending)
                            break
                        }
                        retries[id, default: 0] += 1
                        deferred.insert(id)
                        if retries[id] == 3 {
                            pending.removeAll { $0 == id }
                            retries[id] = nil
                        }
                    }
                }
            }
            guard !Task.isCancelled, let self else { return }
            work = nil
            guard !paused, notice == nil else { return }
            let current = messages.filter { self.pending.contains($0.id) }
            guard let first = current.first else { showNext(); return }
            let group = current.filter { $0.accountID == first.accountID }
            let ids = Set(group.map(\.id))
            pending.removeAll { ids.contains($0) }
            if group.count > 1 { show(.summary(.init(account: first.account, count: group.count)), ids: ids) }
            else { show(.message(first), ids: ids) }
        }
    }

    private func show(_ next: Notice, ids: Set<Int> = [], replay: Bool = false) {
        cancelConfirmation()
        visibleIDs = ids
        replaying = replay
        remaining = displayDuration
        deadline = nil
        hovering = false
        notice = next
        scheduleDismissal()
    }

    private func scheduleDismissal() {
        timer?.cancel()
        timer = nil
        if let deadline { remaining = max(.zero, deadline - .now) }
        deadline = nil
        guard let notice, !paused, !hovering else { return }
        deadline = ContinuousClock.now + remaining
        timer = Task { [weak self, remaining] in
            do { try await Task.sleep(for: remaining) } catch { return }
            guard !Task.isCancelled, let self, self.notice == notice, !paused, !hovering else { return }
            if !replaying, case .message = notice { onTimeout?(notice) }
            clearNotice()
            showNext()
        }
    }

    private func clearNotice() {
        cancelConfirmation()
        timer?.cancel()
        timer = nil
        deadline = nil
        visibleIDs.removeAll()
        hovering = false
        replaying = false
        if notice != nil { notice = nil }
    }

    func isDeliverable(_ notice: Notice) async -> Bool {
        guard active, case .message(let message) = notice,
              let current = try? await client.header(id: message.id) else { return false }
        return active && current == message && !Task.isCancelled
    }

    func replay(_ notice: Notice) async -> Bool {
        let session = start
        guard !paused, case .message(let message) = notice, await isDeliverable(notice),
              !paused, start == session, work == nil else { return false }
        if self.notice == notice { return true }
        if let current = self.notice {
            guard case .message(let prior) = current, !hovering, pending.count < Self.queueLimit else { return false }
            if !replaying { pending.insert(prior.id, at: 0) }
        }
        pending.removeAll { $0 == message.id }
        show(notice, ids: [message.id], replay: true)
        return true
    }

    func respond(_ action: PetMailAction, to message: PetMailMessage) {
        guard !paused, notice == .message(message) else { return }
        if action == .trash {
            guard confirmationSink.confirmation == nil else { return }
            _ = confirmationSink.requestDestructiveConfirmation(Self.trashConfirmation(for: message))
            return
        }
        guard confirmationSink.confirmation?.subject != .mail(message) else { return }
        perform(action, on: message)
    }

    func respond(_ action: PetMailAction, to summary: PetMailSummary) {
        guard !paused, action != .trash, notice == .summary(summary) else { return }
        perform(action) { [client] in try await client.openMail() }
    }

    func confirmTrash(_ message: PetMailMessage) {
        guard !paused, notice == .message(message),
              confirmationSink.confirmation == Self.trashConfirmation(for: message) else {
            cancelConfirmation()
            return
        }
        confirmationSink.cancelDestructiveConfirmation(for: .mail(message))
        perform(.trash, on: message)
    }

    func cancelTrashConfirmation(_ message: PetMailMessage) {
        guard notice == .message(message) else { return }
        confirmationSink.cancelDestructiveConfirmation(for: .mail(message))
    }

    func dismissError(_ text: String) {
        guard !paused, notice == .error(text) else { return }
        clearNotice()
        showNext()
    }

    private static func trashConfirmation(for message: PetMailMessage) -> PetDestructiveConfirmation {
        PetDestructiveConfirmation(
            subject: .mail(message),
            title: "确认移到废纸篓？",
            detail: "邮件将移到所属账户的废纸篓，并再次核对目标。取消或超时不会执行。"
        )
    }

    private func cancelConfirmation() {
        guard let subject = confirmationSink.confirmation?.subject else { return }
        if case .mail = subject { confirmationSink.cancelDestructiveConfirmation() }
    }

    private func perform(_ action: PetMailAction, on message: PetMailMessage) {
        perform(action) { [client] in
            if action == .trash {
                let current = try await client.header(id: message.id)
                guard current == message else { throw PetMailError.missingMessage }
            }
            try await client.perform(action, on: message)
        }
    }

    private func perform(_ action: PetMailAction, run: @escaping @MainActor () async throws -> Void) {
        clearNotice()
        guard action != .dismiss else { showNext(); return }
        work = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await run()
                guard !Task.isCancelled, let self else { return }
                work = nil
                showNext()
            } catch {
                guard !Task.isCancelled, let self else { return }
                work = nil
                let text: String = switch error {
                case PetMailError.notRunning: "请先打开「邮件」App。"
                case PetMailError.denied: "请在系统设置中允许寸空间控制「邮件」。"
                case PetMailError.missingMessage: "这封邮件已不在收件箱。"
                case PetMailError.missingTrash: "找不到此账户的废纸篓，邮件已保留。"
                default: "操作未确认，请在「邮件」中查看。"
                }
                if case PetMailError.denied = error { report(error) }
                if case PetMailError.notRunning = error { report(error) }
                show(.error(text))
            }
        }
    }
}
