import AppKit
import Combine
import IOKit.pwr_mgt

/// One process-wide assertion, independent of the sleep preferences editor and its drafts.
@MainActor
final class TemporaryWake: ObservableObject {
    static let durations = [15, 30, 60, 120]
    static let shared: TemporaryWake = {
        let wake = TemporaryWake(create: { seconds in
            var handle = IOPMAssertionID(kIOPMNullAssertionID)
            // Let macOS turn the assertion off even if the app stalls. We retain
            // ownership of the handle until the matching release succeeds.
            let status = IOPMAssertionCreateWithDescription(
                kIOPMAssertPreventUserIdleSystemSleep as CFString, "寸空间临时保持唤醒" as CFString,
                nil, nil, nil, seconds, kIOPMAssertionTimeoutActionTurnOff as CFString, &handle
            )
            return (status, handle)
        }, release: IOPMAssertionRelease)
        wake.wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main).sink { [weak wake] _ in wake?.checkDeadline() }
        return wake
    }()

    struct Session: Identifiable, Equatable {
        let id = UUID()
        let deadline: ContinuousClock.Instant
        fileprivate let handle: IOPMAssertionID
    }

    enum Failure: String {
        case start = "未能开始保持唤醒，请重试。"
        case stop = "未能提前结束，请重试。系统仍设有原定时限。"
        case expired = "已到期，未能确认释放唤醒请求，请重试。"
    }

    @Published private(set) var session: Session?
    @Published private(set) var failure: Failure?
    private let create: (TimeInterval) -> (IOReturn, IOPMAssertionID)
    private let release: (IOPMAssertionID) -> IOReturn
    private let now: () -> ContinuousClock.Instant
    private let sleepUntil: (ContinuousClock.Instant) async throws -> Void
    private var timer: Task<Void, Never>?
    private var wakeObserver: AnyCancellable?

    init(create: @escaping (TimeInterval) -> (IOReturn, IOPMAssertionID),
         release: @escaping (IOPMAssertionID) -> IOReturn,
         now: @escaping () -> ContinuousClock.Instant = { .now },
         sleepUntil: @escaping (ContinuousClock.Instant) async throws -> Void = {
             try await Task.sleep(until: $0, clock: .continuous)
         }) {
        self.create = create
        self.release = release
        self.now = now
        self.sleepUntil = sleepUntil
    }

    isolated deinit {
        timer?.cancel()
        if let session { _ = release(session.handle) }
    }

    func start(minutes: Int) {
        guard session == nil, Self.durations.contains(minutes) else { return }
        let seconds = minutes * 60
        let deadline = now() + .seconds(seconds)
        let (status, handle) = create(TimeInterval(seconds))
        guard status == kIOReturnSuccess, handle != kIOPMNullAssertionID else {
            failure = .start
            return
        }
        let session = Session(deadline: deadline, handle: handle)
        failure = nil
        self.session = session
        timer = Task { [weak self, sleepUntil] in
            do { try await sleepUntil(deadline) } catch { return }
            guard !Task.isCancelled, self?.session?.id == session.id else { return }
            self?.checkDeadline()
        }
    }

    func remaining(for session: Session) -> Duration {
        max(.zero, now().duration(to: session.deadline))
    }

    // Wall time is presentation only. Changing the system clock cannot extend a session.
    func endDate(for session: Session, at date: Date = .now) -> Date {
        let time = remaining(for: session).components
        return date.addingTimeInterval(Double(time.seconds) + Double(time.attoseconds) / 1e18)
    }

    /// Returns a short, localised end-time label for settings and the status menu.
    /// The monotonic deadline remains the source of truth. `date` is only the wall
    /// clock reference used for presentation and is injectable for tests.
    func endLabel(
        for session: Session,
        at date: Date = .now,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let end = endDate(for: session, at: date)
        var timeStyle = Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)
        timeStyle.calendar = calendar
        timeStyle.timeZone = calendar.timeZone
        let time = end.formatted(timeStyle)
        guard !calendar.isDate(end, inSameDayAs: date) else { return time }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: date),
           calendar.isDate(end, inSameDayAs: tomorrow) { return "明天 \(time)" }
        var dayStyle = Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)
        dayStyle.calendar = calendar
        dayStyle.timeZone = calendar.timeZone
        let day = end.formatted(dayStyle)
        return "\(day) \(time)"
    }

    func checkDeadline() {
        guard let session, failure != .expired, now() >= session.deadline else { return }
        stop(session.id)
    }

    func stop(_ id: UUID) {
        guard let session, session.id == id else { return }
        guard release(session.handle) == kIOReturnSuccess else {
            failure = now() < session.deadline ? .stop : .expired
            return
        }
        timer?.cancel()
        timer = nil
        self.session = nil
        failure = nil
    }

    func prepareForTermination() {
        if let session { stop(session.id) }
    }
}
