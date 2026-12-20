import AppKit
import Combine

/// Deadlines follow wall time, while wellness reminders count only active use.
@MainActor
final class PetCompanion: ObservableObject {
    struct Session: Equatable {
        let start: Date
        let minutes: Int
        let resting: Bool
        var end: Date { start.addingTimeInterval(Double(minutes) * 60) }
        func remaining(at date: Date) -> Int { max(0, Int(ceil(end.timeIntervalSince(date)))) }
        func fraction(at date: Date) -> Double { max(0, min(1, date.timeIntervalSince(start) / (Double(minutes) * 60))) }
        func description(at date: Date) -> String {
            let left = remaining(at: date)
            return String(format: "%02d:%02d", left / 60, left % 60)
        }
    }

    private static let regular: Set<PetAlertKind> = [.eyes, .water, .stretch, .morning, .lateNight, .workSummary]
    private unowned let sink: PetAlertSink
    private var pulses: AnyCancellable?
    private var wake: AnyCancellable?
    private var elapsed: [PetAlertKind: TimeInterval] = [:]
    private var previous: Date?
    private var today: Date?
    private var secondsWorked: TimeInterval = 0
    @Published private(set) var sessions: [PetAlertKind: Session] = [:]
    var isFocusing: Bool { sessions[.focus]?.resting == false }

    init(sink: PetAlertSink) { self.sink = sink }

    func update() {
        for kind in Array(sessions.keys) where !sink.isEnabled(kind) { end(kind) }
        elapsed = elapsed.filter { sink.isEnabled($0.key) }
        if !sink.visible || Self.regular.isDisjoint(with: sink.enabled) { previous = nil }
        sink.refreshFocus()
        observeTime()
    }

    func begin(_ kind: PetAlertKind, minutes: Int, resting: Bool = false, now: Date = .now) {
        guard sink.isEnabled(kind), kind == .focus || kind == .countdown, (1...240).contains(minutes) else { return }
        sink.invalidate(kind)
        sessions[kind] = Session(start: now, minutes: minutes, resting: resting)
        sink.refreshFocus()
        observeTime()
        displayClocks(now: now)
    }

    func end(_ kind: PetAlertKind) {
        sessions[kind] = nil
        sink.setActivity(kind, id: "clock", title: nil)
        sink.refreshFocus()
        observeTime()
    }

    private func observeTime() {
        pulses = nil
        wake = nil
        guard sink.visible, !sessions.isEmpty || !Self.regular.isDisjoint(with: sink.enabled) else { return }
        let seconds: TimeInterval = sessions.isEmpty ? 15 : 1
        pulses = Timer.publish(every: seconds, tolerance: seconds / 10, on: .main, in: .common).autoconnect()
            .sink { [weak self] time in self?.tick(now: time) }
        wake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.previous = nil; self?.tick(now: .now) }
    }

    func tick(now: Date, idle suppliedIdle: TimeInterval? = nil, calendar: Calendar = .current) {
        guard sink.visible else { return }
        // Keep the on-screen clocks accurate without polling for user input every second.
        let elapsed = previous.map { now.timeIntervalSince($0) }
        if !Self.regular.isDisjoint(with: sink.enabled),
           suppliedIdle != nil || sessions.isEmpty || elapsed.map({ $0 >= 15 || $0 < 0 }) ?? true {
            let idle = suppliedIdle ?? CGEventType(rawValue: UInt32.max).map {
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
            } ?? 300
            recordActivity(now: now, idle: idle, calendar: calendar)
        }
        for (kind, session) in sessions where session.end <= now {
            end(kind)
            finished(kind, session: session, now: now)
        }
        displayClocks(now: now)
    }

    private func displayClocks(now: Date) {
        for kind in [PetAlertKind.countdown, .focus] {
            guard let session = sessions[kind] else { continue }
            let title = kind == .countdown ? "倒计时" : (session.resting ? "休息" : "专注")
            sink.setActivity(kind, id: "clock", title: "\(title) \(session.description(at: now))",
                             fraction: session.fraction(at: now), open: .desktopPet, mood: session.resting ? .breakTime : .focus)
        }
    }

    private func finished(_ kind: PetAlertKind, session: Session, now: Date) {
        let restart = PetAlertAction(kind == .countdown ? "再来一次" : "继续专注") { [weak self] in
            guard let self else { return }
            begin(kind, minutes: kind == .countdown ? session.minutes : sink.options.focusMinutes)
        }
        var actions = [restart]
        let title: String
        if kind == .countdown { title = "\(session.minutes) 分钟倒计时结束" }
        else if session.resting { title = "休息结束，准备好了吗？" }
        else {
            title = "完成了 \(session.minutes) 分钟专注"
            let duration = sink.options.restMinutes
            actions.insert(PetAlertAction("休息 \(duration) 分钟") { [weak self] in
                self?.begin(.focus, minutes: duration, resting: true)
            }, at: 0)
        }
        let summary = sink.isEnabled(.workSummary) && kind == .focus && !session.resting ? workText : ""
        sink.post(PetAlert(kind: kind, title: title, detail: summary, mood: .success, actions: actions,
                           isValid: { [weak self] in self?.sessions[kind] == nil && Date().timeIntervalSince(now) < 600 }))
    }

    private var workText: String { "今天已使用 Mac 约 \(Int(secondsWorked / 60)) 分钟。" }

    private func recordActivity(now: Date, idle: TimeInterval, calendar: Calendar) {
        let day = calendar.startOfDay(for: now)
        if today != day {
            today = day
            secondsWorked = sink.defaults.object(forKey: "desktopPet.workDay") as? Date == day
                ? Double(sink.defaults.integer(forKey: "desktopPet.workMinutes")) * 60 : 0
        }
        let delta = previous.map { now.timeIntervalSince($0) } ?? 0
        previous = now
        if idle >= 300 || delta > 90 || delta < 0 { elapsed.removeAll(); return }
        if sink.isEnabled(.workSummary) {
            let old = Int(secondsWorked / 60)
            secondsWorked += delta
            if old != Int(secondsWorked / 60) {
                sink.defaults.set(day, forKey: "desktopPet.workDay")
                sink.defaults.set(Int(secondsWorked / 60), forKey: "desktopPet.workMinutes")
            }
        }
        let hour = calendar.component(.hour, from: now)
        if idle < 60 {
            if (6..<11).contains(hour) {
                let nickname = sink.style.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                daily(.morning, day: day, title: sink.isEnabled(.nickname) && !nickname.isEmpty ? "早安，\(nickname) 来啦" : "早安，今天也一起加油！")
            }
            if hour >= 23 || hour < 5 {
                let night = hour < 5 ? calendar.date(byAdding: .day, value: -1, to: day) ?? day : day
                daily(.lateNight, day: night, title: "夜深了，早点休息吧")
            }
            if hour >= 18 && secondsWorked >= 60 { daily(.workSummary, day: day, title: "今天的工作小结", detail: workText) }
        }
        for (kind, minutes, title) in [(PetAlertKind.water, sink.options.waterMinutes, "喝口水吧"),
                                       (.eyes, sink.options.eyeMinutes, "看看远处，让眼睛休息 20 秒"),
                                       (.stretch, sink.options.stretchMinutes, "工作很久了，起来伸个懒腰吧")] where sink.isEnabled(kind) {
            elapsed[kind, default: 0] += delta
            if elapsed[kind, default: 0] >= Double(minutes * 60) {
                elapsed[kind] = 0
                sink.post(wellnessAlert(kind, title: title))
            }
        }
    }

    private func daily(_ kind: PetAlertKind, day: Date, title: String, detail: String = "") {
        let key = "desktopPet.last.\(kind.rawValue)"
        guard sink.isEnabled(kind), sink.defaults.object(forKey: key) as? Date != day else { return }
        sink.defaults.set(day, forKey: key)
        sink.post(PetAlert(kind: kind, title: title, detail: detail, mood: kind == .lateNight ? .night : .heart))
    }

    private func wellnessAlert(_ kind: PetAlertKind, title: String) -> PetAlert {
        PetAlert(kind: kind, title: title, mood: .breakTime, actions: [PetAlertAction("5 分钟后提醒") { [weak self] in
            guard let self else { return }
            sink.snooze(wellnessAlert(kind, title: title), minutes: 5)
        }])
    }
}
