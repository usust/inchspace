import Foundation

/// Compare a response with earlier successful observations on the same path. Keep these
/// separate from the chart so reviews and a long incident cannot replace their own reference.
private nonisolated struct LatencyHistory {
    private var values: [Double] = []

    var average: Double? {
        guard values.count >= 5 else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    mutating func record(_ milliseconds: Double) {
        values.append(milliseconds)
        if values.count > 20 { values.removeFirst() }
    }

    func isSlow(_ milliseconds: Double, method: NetworkMethod, ongoing: Bool) -> Bool {
        guard let average, average > 0, milliseconds > average else { return false }
        let variance = values.reduce(0) { $0 + ($1 - average) * ($1 - average) } / Double(values.count)
        // Allow the target's usual jitter. Small ICMP times vary more in proportion than HTTPS.
        let margin = max(average * (method == .https ? 0.5 : 2), 2.5 * variance.squareRoot())
        if milliseconds >= average + margin { return true }
        // Avoid repeated recovery/alert pairs close to the boundary, while accepting usual highs.
        return ongoing && milliseconds > average + 0.8 * margin && milliseconds > (values.max() ?? average)
    }
}

/// One streak per target. A failed request and a slow but successful response are different observations.
private nonisolated struct TargetHistory {
    var samples: [NetworkSample] = []
    var lastSuccess: Date?
    var incident: NetworkHealthEvent?
    var slow = false
    var status: NetworkHealthStatus = .unknown
    private var streak: NetworkHealthStatus = .unknown
    private var count = 0
    private var since = Date.distantPast
    private(set) var latency = LatencyHistory()

    private func classify(_ sample: NetworkSample, method: NetworkMethod, automatic: Bool) -> NetworkHealthStatus {
        if sample.isInconclusive { return .unknown }
        guard sample.success, let ms = sample.milliseconds else { return .failed }
        return automatic && latency.isSlow(ms, method: method, ongoing: incident != nil && slow) ? .slow : .normal
    }

    mutating func interrupt(keepingSamples: Bool) {
        let previous = samples
        self = Self()
        if keepingSamples { samples = previous }
    }

    /// Returns the incident that opened, changed or ended, if any. An inconclusive result
    /// interrupts verification and cannot count as either a failure or a recovery.
    mutating func record(_ measurement: NetworkMeasurement, target: NetworkTarget, at date: Date,
                         automatic: Bool) -> NetworkHealthEvent? {
        var sample = NetworkSample(date: date, milliseconds: measurement.milliseconds, failure: measurement.failure)
        if target.method == .gateway, lastSuccess == nil, sample.failure == .timeout || sample.failure == .connection {
            sample.failure = .gatewaySilent
        }
        if sample.success { lastSuccess = date }
        samples.append(sample)
        if samples.count > 60 { samples.removeFirst() }
        let result = classify(sample, method: target.method, automatic: automatic)

        guard automatic, result != .unknown else {
            var stopped = incident
            stopped?.end = date
            incident = nil
            status = result
            count = 0
            return stopped
        }
        if result != streak || count == 0 { streak = result; since = date; count = 0 }
        count += 1
        if result == .normal {
            guard var resolved = incident else {
                if let ms = sample.milliseconds { latency.record(ms) }
                status = .normal
                return nil
            }
            guard count >= 2 else { status = .recovering; return nil }
            resolved.end = date
            resolved.resolved = true
            incident = nil
            status = .normal
            return resolved
        }

        guard count >= 3 else {
            status = .recovering
            return nil
        }
        status = result
        let isSlow = result == .slow
        guard incident == nil || isSlow != slow else { return nil }
        let scope = target.group.title
        let title: String
        let detail: String
        if isSlow, let ms = sample.milliseconds, let average = latency.average {
            title = incident == nil ? "\(scope)目标响应明显变慢" : "\(scope)目标已连接，响应仍慢"
            detail = "近期平均 \(NetworkTrendStats.ms(average))，连续 3 次明显变慢，最近一次 \(NetworkTrendStats.ms(ms))。"
        } else {
            title = target.method == .gateway ? "内网网关未响应" : "\(scope)目标访问异常"
            let last = sample.failure?.title ?? "连接失败"
            let identical = samples.suffix(3).allSatisfy { $0.failure == sample.failure }
            detail = identical ? "连续 3 次\(last)。" : "连续 3 次检测失败，最近一次为\(last)。"
        }
        slow = isSlow
        if incident == nil {
            incident = NetworkHealthEvent(targetID: target.id, start: since, group: target.group, title: title, detail: detail)
        } else {
            incident?.title = title
            incident?.detail = detail
        }
        return incident
    }
}

/// Transient observations are never part of the saved configuration. History rows can be cleared
/// independently of active incidents, so clearing the list never triggers a second notification.
nonisolated struct NetworkHealthAnalyzer {
    private var histories: [UUID: TargetHistory] = [:]
    private var offline: NetworkHealthEvent?
    private(set) var events: [NetworkHealthEvent] = []

    func samples(for id: UUID) -> [NetworkSample] { histories[id]?.samples ?? [] }
    func lastSuccess(for id: UUID) -> Date? { histories[id]?.lastSuccess }
    func recentAverage(for id: UUID) -> Double? { histories[id]?.latency.average }
    func status(for id: UUID) -> NetworkHealthStatus { histories[id]?.status ?? .unknown }
    func needsReview(_ id: UUID) -> Bool { status(for: id) == .recovering }

    static func groupStatus(_ states: [NetworkHealthStatus]) -> NetworkHealthStatus {
        guard !states.isEmpty else { return .unconfigured }
        if states.allSatisfy({ $0 == .paused }) { return .paused }
        if states.contains(.failed) { return states.allSatisfy { $0 == .failed } ? .failed : .partial }
        if states.contains(.slow) { return .slow }
        if states.contains(.recovering) { return .recovering }
        if states.contains(.checking) { return .checking }
        // A gateway that cannot be identified or has never answered says nothing about its peers.
        return states.contains(.normal) ? .normal : .unknown
    }

    mutating func record(_ measurement: NetworkMeasurement, for target: NetworkTarget, at date: Date,
                         automatic: Bool) -> NetworkHealthNotice? {
        let old = histories[target.id]?.incident?.id
        guard let change = histories[target.id, default: TargetHistory()].record(measurement, target: target,
                                                                                at: date, automatic: automatic) else { return nil }
        update(change, new: old == nil)
        guard change.resolved, target.alerts else { return nil }
        return recovery(for: change, milliseconds: measurement.milliseconds)
    }

    mutating func confirmPath(connected: Bool, since: Date, at date: Date) -> NetworkHealthNotice? {
        if !connected, offline == nil {
            let issue = NetworkHealthEvent(targetID: nil, start: since, group: nil, title: "本机暂无可用上网连接",
                                           detail: "请检查 Wi-Fi 或网线。")
            offline = issue
            update(issue, new: true)
        } else if connected, var resolved = offline {
            offline = nil
            resolved.end = date
            resolved.resolved = true
            update(resolved, new: false)
            return recovery(for: resolved, milliseconds: nil)
        }
        return nil
    }

    func notices(for targets: [NetworkTarget]) -> [NetworkHealthNotice] {
        if let offline {
            return [.init(id: offline.id, targetID: nil, group: nil, title: offline.title,
                          detail: offline.detail, offline: true, slow: false)]
        }
        return targets.compactMap { target in
            guard target.alerts, let history = histories[target.id], let issue = history.incident else { return nil }
            return .init(id: issue.id, targetID: target.id, group: target.group, title: issue.title,
                         detail: issue.detail, offline: false, slow: history.slow)
        }
    }

    private func recovery(for event: NetworkHealthEvent, milliseconds: Double?) -> NetworkHealthNotice {
        let seconds = Int(event.duration(at: event.end ?? event.start))
        var detail = seconds < 60 ? "异常持续 \(seconds) 秒" : "异常持续 \(seconds / 60) 分 \(seconds % 60) 秒"
        if let ms = milliseconds { detail += "，当前 \(Int(ms.rounded())) ms" }
        let title = event.group.map { "\($0.title)目标已恢复" } ?? "本机网络路径已恢复"
        if event.group == nil { detail += "，正在复核检测目标" }
        return .init(id: event.id, targetID: event.targetID, group: event.group, title: title,
                     detail: detail + "。", offline: event.group == nil, slow: false)
    }

    private mutating func update(_ event: NetworkHealthEvent, new: Bool) {
        if new {
            events.insert(event, at: 0)
            if events.count > 50 { events.removeLast() }
        } else if let index = events.firstIndex(where: { $0.id == event.id }) {
            events[index] = event
        }
    }

    mutating func clearEvents() { events.removeAll() }

    /// Keep a continuous record for targets whose measurements are still comparable after editing.
    mutating func retainTargets(_ ids: Set<UUID>, at date: Date) {
        for index in events.indices where events[index].end == nil {
            if let id = events[index].targetID, !ids.contains(id) { events[index].end = date }
        }
        histories = histories.filter { ids.contains($0.key) }
    }

    /// A changed path, pause or edit ends observations without manufacturing a recovery.
    mutating func interrupt(at date: Date, keepSamples: Bool = false, keepOffline: Bool = false) {
        for index in events.indices where events[index].end == nil {
            if !keepOffline || events[index].targetID != nil { events[index].end = date }
        }
        if !keepOffline { offline = nil }
        if keepSamples {
            for id in histories.keys { histories[id]?.interrupt(keepingSamples: true) }
        } else { histories.removeAll() }
    }
}
