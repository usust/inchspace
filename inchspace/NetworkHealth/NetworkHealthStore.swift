import AppKit
import Combine

/// Keeps the user's opt-in and the exact set of authorized destinations together. A missing or invalid
/// record falls back to manual mode, even if a previous version used different default endpoints.
private nonisolated struct NetworkPreferences: Codable {
    static let key = "networkHealth.preferences.v1"
    var settings: NetworkHealthSettings
    var automatic: Bool
}

@MainActor
final class NetworkHealthStore: ObservableObject {
    static let shared = NetworkHealthStore(defaults: .standard, sink: .shared)
    typealias Probe = @Sendable (NetworkTarget, NetworkHealthPath) async throws -> NetworkMeasurement
    typealias Sleep = @MainActor (TimeInterval) async throws -> Void

    @Published private(set) var settings: NetworkHealthSettings
    @Published private(set) var automatic: Bool
    @Published private(set) var running = false
    @Published private(set) var reviewPending = false
    @Published private(set) var paused = false
    @Published private(set) var reconnecting = false
    @Published private(set) var path: NetworkHealthPath?
    @Published private(set) var pathChangedAt: Date?
    @Published private(set) var lastCheck: Date?
    @Published private(set) var revealID: UUID?
    @Published var selection: UUID?
    @Published private var analyzer = NetworkHealthAnalyzer()

    private let defaults: UserDefaults
    private let sink: PetAlertSink?
    private lazy var bridge = sink.map { NetworkPetAlertBridge(sink: $0, store: self) }
    private let probe: Probe
    private let now: @MainActor () -> Date
    private let sleep: Sleep
    private let observer = NetworkHealthPathObserver()
    private var observations: [AnyCancellable] = []
    private var started = false
    private var pageVisible = false
    private var sleeping = false
    private var needsSettle = false
    private var manualPending = false
    private var lastObservedPath: NetworkHealthPath?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var limitedUntil: [String: Date] = [:]

    init(defaults: UserDefaults, sink: PetAlertSink? = nil, probe: @escaping Probe = NetworkHealthProbe.measure,
         now: @escaping @MainActor () -> Date = { .now }, sleep: @escaping Sleep = { try await Task.sleep(for: .seconds($0)) }) {
        self.defaults = defaults
        self.sink = sink
        self.probe = probe
        self.now = now
        self.sleep = sleep
        if let data = defaults.data(forKey: NetworkPreferences.key),
           let config = try? JSONDecoder().decode(NetworkPreferences.self, from: data), config.settings.validationError == nil {
            settings = config.settings
            automatic = config.automatic && !config.settings.enabledTargets.isEmpty
        } else {
            settings = .initial
            automatic = false
        }
    }

    var enabledTargets: [NetworkTarget] { settings.enabledTargets }
    var events: [NetworkHealthEvent] { analyzer.events }
    func samples(for id: UUID) -> [NetworkSample] { analyzer.samples(for: id) }
    func lastSuccess(for id: UUID) -> Date? { analyzer.lastSuccess(for: id) }
    func recentAverage(for id: UUID) -> Double? { analyzer.recentAverage(for: id) }
    func nextAllowedCheck(for target: NetworkTarget) -> Date? {
        guard let until = limitedUntil[target.endpointKey], until > now() else { return nil }
        return until
    }
    func clearEvents() { analyzer.clearEvents() }

    func reveal(_ targetID: UUID?) {
        selection = targetID.flatMap { key in enabledTargets.contains { $0.id == key } ? key : nil }
        revealID = UUID()
    }

    func status(for id: UUID) -> NetworkHealthStatus {
        guard let target = enabledTargets.first(where: { $0.id == id }), !paused else { return .paused }
        if reconnecting { return .checking }
        if path?.connected == false, target.group != .lan { return .paused }
        if running && analyzer.samples(for: id).isEmpty { return .checking }
        return analyzer.status(for: id)
    }

    func status(for group: NetworkGroup) -> NetworkHealthStatus {
        guard settings.isEnabled(group) else { return .paused }
        let targets = enabledTargets.filter { $0.group == group }
        return NetworkHealthAnalyzer.groupStatus(targets.map { status(for: $0.id) })
    }

    func overviewTarget(in targets: [NetworkTarget]) -> NetworkTarget? {
        targets.first { analyzer.samples(for: $0.id).last?.isInconclusive == false } ?? targets.first
    }

    var summary: String {
        if sleeping { return "等待 Mac 唤醒" }
        if reconnecting { return "网络发生变化，正在等待连接稳定" }
        if path?.connected == false { return "本机暂无可用上网连接，内网以实际检测结果为准" }
        if enabledTargets.isEmpty { return "请添加或启用检测目标" }
        if paused { return "自动监测已暂停，可随时单次检测" }
        if lastCheck == nil { return running ? "正在检测连接和延迟" : "选择检测目标，查看内网、公网与外网的访问情况" }
        let groups = NetworkGroup.allCases.filter { group in enabledTargets.contains { $0.group == group } }
        let results = groups.map { ($0, status(for: $0)) }
        if results.allSatisfy({ $0.1 == .normal }) {
            let pending = enabledTargets.count { status(for: $0.id) == .unknown }
            return pending == 0 ? "所有已检测目标均正常" : "已确认的目标均正常，另有 \(pending) 个待确认"
        }
        return results.map { group, state in
            let name = settings.name(for: group)
            guard state == .failed else { return name + state.title }
            let members = enabledTargets.filter { $0.group == group }
            return name + (members.count > 1 ? "目标均异常" : "目标访问异常")
        }.joined(separator: "，")
    }

    // The application owns this lifecycle. Opening a page can attach a passive path observer only.
    func start() {
        guard !started else { return }
        started = true
        _ = bridge
        let center = NSWorkspace.shared.notificationCenter
        observations = [center.publisher(for: NSWorkspace.willSleepNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.willSleep() },
            center.publisher(for: NSWorkspace.didWakeNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.didWake() }]
        refreshObserver()
    }

    func stop() {
        started = false
        cancelWork()
        observer.stop()
        observations.removeAll()
        analyzer.interrupt(at: now())
        bridge?.reset()
        path = nil
        lastObservedPath = nil
        lastCheck = nil
    }

    isolated deinit { task?.cancel() }

    func setPageVisible(_ visible: Bool) {
        pageVisible = visible
        if !visible && !automatic { cancelWork() }
        refreshObserver()
    }

    private func refreshObserver() {
        guard started else { return }
        if (pageVisible || automatic) && !sleeping {
            observer.start { [weak self] in self?.updatePath($0) }
        } else {
            observer.stop()
            path = nil
        }
    }

    func willSleep() {
        sleeping = true
        cancelWork()
        observer.stop()
        path = nil
        analyzer.interrupt(at: now(), keepSamples: true)
        bridge?.reset()
        lastCheck = nil
    }

    func didWake() {
        sleeping = false
        needsSettle = true
        refreshObserver()
    }

    func updatePath(_ snapshot: NetworkHealthPath) {
        guard !sleeping, path != snapshot || needsSettle else { return }
        let previous = lastObservedPath
        let settle = needsSettle || (previous != nil && previous != snapshot) || !snapshot.connected
        needsSettle = false
        let pending = manualPending
        cancelWork()
        manualPending = pending
        path = snapshot
        if previous != snapshot {
            pathChangedAt = now()
            lastObservedPath = snapshot
            if previous != nil {
                lastCheck = nil
                analyzer.interrupt(at: now(), keepOffline: true)
                if automatic { bridge?.pathChanged() }
            }
        }
        if automatic && settle { stabilizePath() }
        else if automatic || manualPending { startRound() }
    }

    private func stabilizePath() {
        reconnecting = true
        let since = now()
        schedule(after: 5) { store in
            store.reconnecting = false
            guard let path = store.path else { return }
            let restored = store.analyzer.confirmPath(connected: path.connected, since: since, at: store.now())
            store.bridge?.update(store.analyzer.notices(for: store.enabledTargets), recovered: [restored].compactMap { $0 })
            store.startRound()
        }
    }

    func save(_ value: NetworkHealthSettings) {
        guard value.validationError == nil, value != settings else { return }
        let old = Dictionary(uniqueKeysWithValues: enabledTargets.map { ($0.id, $0) })
        let new = value.enabledTargets
        let retained = Set(new.filter { target in old[target.id].map(target.hasSameMeasurement) == true }.map(\.id))
        let targetsChanged = retained.count != old.count || retained.count != new.count
        let reschedule = automatic && settings.interval != value.interval && !running && !reviewPending
        // Keep the stabilization timer when switching networks. Its callback reads the current settings.
        let restart = !reconnecting && (targetsChanged || reschedule)
        if restart || new.isEmpty { cancelWork() }
        settings = value
        if let selection, !new.contains(where: { $0.id == selection }) { self.selection = nil }
        if new.isEmpty {
            automatic = false
            analyzer.interrupt(at: now())
            bridge?.reset()
        } else {
            analyzer.retainTargets(retained, at: now())
            if automatic { bridge?.settingsChanged(analyzer.notices(for: new)) }
        }
        if targetsChanged { lastCheck = retained.compactMap { analyzer.samples(for: $0).last?.date }.max() }
        persist()
        refreshObserver()
        if automatic && restart { beginMonitoring() }
    }

    func setAutomatic(_ value: Bool) {
        guard value != automatic, !value || !enabledTargets.isEmpty else { return }
        cancelWork()
        automatic = value
        paused = !value
        analyzer.interrupt(at: now(), keepSamples: true)
        bridge?.reset()
        persist()
        refreshObserver()
        if value { beginMonitoring() }
    }

    private func persist() {
        let saved = NetworkPreferences(settings: settings, automatic: automatic)
        defaults.set(try? JSONEncoder().encode(saved), forKey: NetworkPreferences.key)
    }

    private func beginMonitoring() {
        guard !sleeping, let path else { return }
        if !path.connected || needsSettle { stabilizePath() } else { startRound() }
    }

    func checkNow() {
        guard !sleeping, !running, !reconnecting, !reviewPending, !enabledTargets.isEmpty else { return }
        paused = false
        guard path != nil else { manualPending = true; return }
        task?.cancel()
        startRound()
    }

    private func cancelWork() {
        generation = UUID()
        task?.cancel()
        task = nil
        running = false
        reviewPending = false
        reconnecting = false
        manualPending = false
    }

    private func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor (NetworkHealthStore) -> Void) {
        let token = generation
        task = Task { [weak self, sleep] in
            do { try await sleep(seconds) } catch { return }
            guard let self, !Task.isCancelled, generation == token, automatic else { return }
            action(self)
        }
    }

    /// An automatic cycle includes at most two short reviews, and only for targets with a pending streak.
    private func startRound(review: Set<UUID>? = nil, remaining: Int = 2, cycleStart: Date? = nil) {
        guard !sleeping, !running, let path else { return }
        reviewPending = false
        manualPending = false
        let date = now()
        limitedUntil = limitedUntil.filter { $0.value > date }
        let targets = enabledTargets.filter { target in
            (path.connected || target.group == .lan) && (review?.contains(target.id) ?? true) && limitedUntil[target.endpointKey] == nil
        }
        guard !targets.isEmpty else {
            if automatic { schedule(after: TimeInterval(settings.interval)) { $0.startRound() } }
            return
        }
        let token = generation
        running = true
        task = Task { [weak self, probe, now] in
            // Publish a complete round and its notifications together, keeping the actual observation times.
            var results: [(NetworkTarget, NetworkMeasurement, Date)] = []
            await withTaskGroup(of: (NetworkTarget, NetworkMeasurement)?.self) { group in
                var pending = targets.makeIterator()
                func enqueue(_ target: NetworkTarget) {
                    group.addTask {
                        do { return (target, try await probe(target, path)) }
                        catch is CancellationError { return nil }
                        catch { return (target, NetworkMeasurement(failure: .unavailable)) }
                    }
                }
                for _ in 0..<min(4, targets.count) { if let target = pending.next() { enqueue(target) } }
                for await result in group {
                    guard !Task.isCancelled else { group.cancelAll(); break }
                    if let (target, measurement) = result {
                        let time = now()
                        // Honor Retry-After even if a path change cancels the rest of this round.
                        if let delay = measurement.retryAfter, delay > 0 {
                            self?.limitedUntil[target.endpointKey] = time.addingTimeInterval(delay)
                        }
                        results.append((target, measurement, time))
                    }
                    if let target = pending.next() { enqueue(target) }
                }
            }
            guard let self, !Task.isCancelled, generation == token else { return }
            let current = Dictionary(uniqueKeysWithValues: enabledTargets.map { ($0.id, $0) })
            let recovered = results.compactMap { target, measurement, time -> NetworkHealthNotice? in
                guard let active = current[target.id] else { return nil }
                return self.record(measurement, for: active, at: time)
            }
            running = false
            task = nil
            guard automatic else { return }
            let normalGroups = NetworkGroup.allCases.filter { self.status(for: $0) == .normal }
            bridge?.update(analyzer.notices(for: enabledTargets), recovered: recovered, normalGroups: normalGroups)
            let retry = Set(targets.filter { self.analyzer.needsReview($0.id) && self.limitedUntil[$0.endpointKey] == nil }.map(\.id))
            let start = cycleStart ?? date
            if !retry.isEmpty && remaining > 0 {
                reviewPending = true
                schedule(after: 5) { $0.startRound(review: retry, remaining: remaining - 1, cycleStart: start) }
            } else {
                let elapsed = max(0, now().timeIntervalSince(start))
                schedule(after: max(1, TimeInterval(settings.interval) - elapsed)) { $0.startRound() }
            }
        }
    }

    private func record(_ result: NetworkMeasurement, for target: NetworkTarget, at date: Date) -> NetworkHealthNotice? {
        lastCheck = date
        return analyzer.record(result, for: target, at: date, automatic: automatic)
    }
}
