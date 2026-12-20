import AppKit
import Combine
import EventKit

nonisolated struct PetScheduleWindow {
    private var lastCheck: Date?
    private var notified = Set<PetScheduledItem.ID>()
    private(set) var active: [PetScheduledItem.ID: PetScheduledItem] = [:]

    /// Start with a short grace period. Wake from sleep can cover missed due times without
    /// replaying the user's entire backlog when this feature is first enabled.
    mutating func update(_ items: [PetScheduledItem], now: Date) -> [PetScheduledItem] {
        let since = min(lastCheck ?? now, now).addingTimeInterval(-300)
        lastCheck = now
        active = Dictionary(items.filter { $0.expires > now }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        notified.formIntersection(active.keys)
        return active.values.sorted { $0.alertDate < $1.alertDate }.filter {
            $0.alertDate <= now && ($0.eventEnd != nil || $0.id.date >= since) && notified.insert($0.id).inserted
        }
    }

    func delay(at now: Date) -> TimeInterval {
        let next = active.values.map(\.alertDate).filter { $0 > now }.min()
        return max(1, min(60, next?.timeIntervalSince(now) ?? 60))
    }
}

@MainActor
final class PetScheduleMonitor: PetAlertMonitor {
    private let kind: PetAlertKind
    private unowned let sink: PetAlertSink
    private let source: PetScheduleSource
    private var window = PetScheduleWindow()
    private var changes: AnyCancellable?
    private var fetch: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    init(kind: PetAlertKind, sink: PetAlertSink) {
        self.kind = kind
        self.sink = sink
        source = PetScheduleSource(events: kind == .calendar)
    }

    func start() {
        guard changes == nil else { return }
        changes = NotificationCenter.default.publisher(for: .EKEventStoreChanged)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    func stop() {
        changes = nil
        timer?.cancel()
        timer = nil
        fetch?.cancel()
        fetch = nil
        window = PetScheduleWindow()
    }

    isolated deinit { stop() }

    private func refresh() {
        guard changes != nil, fetch == nil else { return }
        timer?.cancel()
        fetch = Task { [weak self, source] in
            do {
                let items = try await source.items(now: .now)
                guard !Task.isCancelled, let self else { return }
                sink.status(kind, nil)
                let now = Date()
                for item in window.update(items, now: now) { sink.post(alert(for: item)) }
            } catch {
                guard !Task.isCancelled, let self else { return }
                if case PetScheduleError.denied = error {
                    window = PetScheduleWindow()
                    let name = kind == .calendar ? "日历" : "提醒事项"
                    sink.status(kind, "请在「隐私与安全性 → \(name)」允许完全访问。")
                } else { sink.status(kind, PetScheduleError.unavailable.localizedDescription) }
            }
            guard let self else { return }
            fetch = nil
            let delay = window.delay(at: .now)
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.refresh()
            }
        }
    }

    private func isCurrent(_ item: PetScheduledItem) -> Bool {
        changes != nil && window.active[item.id] == item && item.expires > Date()
    }

    private func alert(for item: PetScheduledItem) -> PetAlert {
        let event = kind == .calendar
        var actions: [PetAlertAction] = []
        if let link = item.meeting {
            actions.append(PetAlertAction("加入会议") { [weak self] in
                guard let self, self.isCurrent(item),
                      try await self.source.items(now: .now).contains(item), !Task.isCancelled,
                      self.isCurrent(item), NSWorkspace.shared.open(link) else { throw PetScheduleError.cannotOpen }
            })
        } else if event {
            actions.append(PetAlertAction("打开日历") {
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal"),
                      NSWorkspace.shared.open(url) else { throw PetScheduleError.cannotOpen }
            })
        } else if item.canComplete {
            actions.append(PetAlertAction("标记完成") { [weak self] in
                guard let self, self.isCurrent(item) else { throw PetScheduleError.changed }
                try await self.source.complete(item)
                self.refresh()
            })
        }
        let minutes = event ? 2 : 10
        if item.expires.timeIntervalSinceNow > Double(minutes * 60) {
            actions.append(PetAlertAction("\(minutes) 分钟后提醒") { [weak self] in
                guard let self, self.isCurrent(item) else { return }
                self.sink.snooze(self.alert(for: item), minutes: minutes)
            })
        }
        let time = item.id.date.formatted(date: .omitted, time: .shortened)
        let title = event ? "\(time) 开始" : "\(time) 到期"
        return PetAlert(kind: kind, title: title, detail: item.title, mood: .alarm, actions: actions,
                        isValid: { [weak self] in self?.isCurrent(item) == true })
    }
}
