import Foundation

@MainActor
protocol NetworkPetSource: AnyObject {
    var automatic: Bool { get }
    var path: NetworkHealthPath? { get }
    func reveal(_ targetID: UUID?)
    func checkNow()
}

extension NetworkHealthStore: NetworkPetSource {}

/// Consumes confirmed transitions from the app's monitor. The pet never runs its own probes.
@MainActor
final class NetworkPetAlertBridge {
    private let sink: PetAlertSink
    private weak var store: (any NetworkPetSource)?
    private var active: [NetworkHealthNotice] = []
    // A change in severity retires the original bubble permanently, even if it was snoozed.
    private var unchanged = Set<UUID>()
    private var displayed = Set<UUID>()
    // Recoveries expire on a path change or a new incident on that target.
    private var recoveries: [UUID?: UUID] = [:]
    private var suppressedWiFiDisconnect = false

    init(sink: PetAlertSink, store: any NetworkPetSource) {
        self.sink = sink
        self.store = store
        sink.networkAlerts = self
    }

    var monitoring: Bool { store?.automatic == true }

    /// The recovery monitor can restart independently or ignore a very short loss.
    func beginWiFiInterruption() {
        suppressedWiFiDisconnect = false
    }

    /// Wi-Fi changes remain independent when another interface provides the default path.
    func handlesWiFiChange(restored: Bool) -> Bool {
        let enabled = monitoring && sink.isEnabled(.networkHealth)
        if restored {
            defer { suppressedWiFiDisconnect = false }
            return enabled && (active.contains(where: \.offline) || (suppressedWiFiDisconnect && sink.isEnabled(.network)))
        }
        // Wi-Fi reports a loss after 3 s, before the default path is confirmed offline at 5 s.
        let suppressed = enabled && store?.path?.connected == false
        suppressedWiFiDisconnect = suppressed && sink.isEnabled(.wifiRestored)
        return suppressed
    }

    func reset() {
        active.removeAll()
        sink.invalidate(.networkHealth)
    }

    func pathChanged() {
        recoveries.removeAll()
        // A displayed default-path outage can still recover after the new connection settles.
        update(active.filter(\.offline), recovered: [])
    }

    func settingsChanged(_ notices: [NetworkHealthNotice]) {
        // Invalidate stale actions while retaining delivery records for unchanged targets.
        // Enabling reminders during an existing incident does not replay it.
        recoveries.removeAll()
        active = notices
        update(notices, recovered: [])
    }

    func forgetDeliveries() {
        suppressedWiFiDisconnect = false
        unchanged.removeAll()
        displayed.removeAll()
        recoveries.removeAll()
    }

    func update(_ notices: [NetworkHealthNotice], recovered: [NetworkHealthNotice], normalGroups: [NetworkGroup] = []) {
        guard monitoring else { reset(); return }
        let previous = Set(active.map(\.id))
        let started = notices.filter { !previous.contains($0.id) }
        let affected = Set(notices.map(\.targetID))
        let resolved = recovered.filter { displayed.contains($0.id) && !affected.contains($0.targetID) }

        // Advance even while muted or hidden. Enabling alerts must not replay an old incident.
        unchanged.formIntersection(notices.filter { active.contains($0) }.map(\.id))
        unchanged.formUnion(started.map(\.id))
        active = notices
        displayed.formIntersection(notices.map(\.id))
        for target in affected { recoveries[target] = nil }
        for notice in resolved { recoveries[notice.targetID] = notice.id }
        sink.pruneInvalid()
        post(started, recovery: false, normalGroups: normalGroups)
        post(resolved, recovery: true)
    }

    private func destination(in notices: [NetworkHealthNotice], recovery: Bool) -> NetworkHealthNotice? {
        // A batch's count and summary are valid only while every original item still matches.
        guard monitoring, notices.allSatisfy({ recovery ? recoveries[$0.targetID] == $0.id : unchanged.contains($0.id) }) else { return nil }
        return notices.first(where: \.offline) ?? notices.first
    }

    private func post(_ notices: [NetworkHealthNotice], recovery: Bool, normalGroups: [NetworkGroup] = []) {
        guard let first = notices.first(where: \.offline) ?? notices.first else { return }
        let mood: PetMood = recovery ? .success : first.offline ? .offline : notices.allSatisfy(\.slow) ? .alarm : .failure
        let actions = [
            PetAlertAction("查看详情") { [weak self] in
                self?.sink.open(.networkHealth) { [weak self] in
                    guard let self, monitoring, sink.isEnabled(.networkHealth), !sink.quiet,
                          let item = destination(in: notices, recovery: recovery) else { return }
                    store?.reveal(item.targetID)
                }
            },
            PetAlertAction("重新检测") { [weak self] in self?.store?.checkNow() },
            .settings("打开网络设置", "com.apple.Network-Settings.extension")
        ]
        let message = Self.message(for: first, batch: notices, recovery: recovery)
        let context = normalGroups.isEmpty ? "" : "本轮\(normalGroups.map(\.title).joined(separator: "和"))正常。"
        sink.post(PetAlert(kind: .networkHealth, title: message.title, detail: context + message.detail,
                           mood: mood, actions: actions, onDisplay: { [weak self] in
            guard let self, !recovery, destination(in: notices, recovery: false) != nil else { return }
            displayed.formUnion(notices.map(\.id))
        }, isValid: { [weak self] in
            self?.destination(in: notices, recovery: recovery) != nil
        }))
    }

    private static func message(for first: NetworkHealthNotice, batch: [NetworkHealthNotice], recovery: Bool)
        -> (title: String, detail: String) {
        guard batch.count > 1 else { return (first.title, first.detail) }
        let scope = batch.allSatisfy { $0.group == first.group } ? (first.group?.title ?? "网络") : "网络"
        if recovery { return ("\(batch.count) 项\(scope)检测已恢复", "其中一项 · \(first.detail)") }
        if first.offline { return (first.title, "同时有 \(batch.count - 1) 个检测目标异常。") }
        let issue = batch.allSatisfy(\.slow) ? "响应偏慢" : "访问异常"
        if batch.allSatisfy({ !$0.slow && $0.detail == first.detail }) {
            return ("\(scope)目标\(issue)", "\(batch.count) 个目标均\(first.detail)")
        }
        return ("\(scope)目标\(issue)", "本轮发现 \(batch.count) 个目标\(issue)，可查看各项检测结果。")
    }
}
