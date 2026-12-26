import AppKit
import Combine

nonisolated enum PetAlertKind: String, CaseIterable, Codable, Sendable {
    case downloads, screenshots, clipboard, calendar, reminders
    case battery, disk, volume, network, networkHealth, headphones, microphone, camera, display, breakTime
    case runner, terminal, fileSync, autoArchive, remoteFiles, servers, xen, aiChat, codex, updates
    case wechat, qq, feishu, messages
    case music, idle, night
    case drop, duplicates, screenshotClutter, desktopClutter, downloadBacklog, largeDownloads, qr, multiline, code, manual
    case aiApproval, aiActivity, transferProgress, serviceReady, portConflict, dependencyInstall, pythonReady
    case docker, git, githubActions, sshRecovered, transferNearEnd
    case weatherRain, weatherSun, christmas, springFestival, birthday, petting, multiTap, randomIdle, personality, dailyPet, customPet
    case cpu, memory, thermal, wifiRestored, headphoneBattery, unplugged, externalSpace
    case focus, countdown, water, eyes, morning, lateNight, stretch, workSummary
    case walk, dock, nickname

    var clipboardSource: Bool { [.clipboard, .qr, .multiline, .code].contains(self) }
    var interactive: Bool { self == .manual || self == .drop }
}

nonisolated enum PetMood: Equatable {
    case normal, letter, parcel, alarm, success, failure, charging, offline, busy, music, idle, night
    case thinking, working, hot, sweating, transfer, approval, heart, playful, focus, breakTime
}

@MainActor
protocol PetAlertMonitor: AnyObject {
    func start()
    func stop()
}

@MainActor
struct PetAlertAction {
    let title: String
    let destructive: Bool
    let run: @MainActor () async throws -> Void

    init(_ title: String, destructive: Bool = false, _ run: @escaping @MainActor () async throws -> Void) {
        self.title = title
        self.destructive = destructive
        self.run = run
    }
}

enum PetDestructiveSubject: Equatable {
    case alert(id: UUID, actionIndex: Int)
    case mail(PetMailMessage)
}

struct PetDestructiveConfirmation: Equatable {
    let subject: PetDestructiveSubject
    let title: String
    let detail: String
}

enum PetDestructiveDecision {
    case requested, confirmed, cancelled
}

enum PetDestructivePolicy {
    /// A confirmation is only meaningful when the bubble can identify the target first.
    static func allowsBubbleAction(detailsVisible: Bool) -> Bool { detailsVisible }
}

@MainActor
struct PetAlert: Identifiable {
    let id = UUID()
    let created = Date()
    let fileCount: Int
    let files: [PetFile]
    let kind: PetAlertKind
    let title: String
    let detail: String
    let symbol: String
    let thumbnail: NSImage?
    let mood: PetMood
    let actions: [PetAlertAction]
    /// A queued alert can expire before it reaches the bubble. Resuming or replaying can present it again.
    let onDisplay: (@MainActor () -> Void)?
    let isValid: @MainActor () -> Bool

    init(kind: PetAlertKind, title: String, detail: String = "", symbol: String? = nil,
         thumbnail: NSImage? = nil, mood: PetMood = .normal, actions: [PetAlertAction] = [],
         fileCount: Int = 1, files: [PetFile] = [], onDisplay: (@MainActor () -> Void)? = nil,
         isValid: @escaping @MainActor () -> Bool = { true }) {
        self.fileCount = fileCount
        self.files = files
        self.kind = kind
        self.title = title
        self.detail = detail
        self.symbol = symbol ?? kind.symbol
        self.thumbnail = thumbnail
        self.mood = mood
        self.actions = actions
        self.onDisplay = onDisplay
        self.isValid = isValid
    }
}

/// Keep event data and callbacks in memory only. The app can keep running without its main window.
@MainActor
final class PetAlertSink: ObservableObject {
    static let shared = PetAlertSink(defaults: .standard)
    static let missedStorageKey = "desktopPet.missed.v1"
    typealias Factory = @MainActor (PetAlertKind, PetAlertSink) -> (any PetAlertMonitor)?
    private let factory: Factory
    let defaults: UserDefaults
    lazy var style = PetStyleStore(defaults: defaults)
    lazy var companion = PetCompanion(sink: self)
    @Published var options: PetPreferences {
        didSet {
            options.save(to: defaults)
            if !options.keepMissed { clearMissed() }
            if oldValue.importantOnly != options.importantOnly { refreshFocus() }
            if oldValue.privateMode != options.privateMode || oldValue.showsDetails != options.showsDetails {
                cancelDestructiveConfirmation()
            }
        }
    }
    @Published private(set) var activity: PetActivity?
    @Published private(set) var missed: [PetMissed] = []
    @Published private(set) var focused = false
    @Published private(set) var mutedUntil: Date?
    private var scheduledQuiet = false
    private var muteTask: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private var activities: [PetActivity] = []
    weak var repository: LaunchpadRepository?
    weak var networkAlerts: NetworkPetAlertBridge?
    @Published private(set) var enabled: Set<PetAlertKind>
    @Published private(set) var statuses: [PetAlertKind: String] = [:]
    @Published private(set) var notice: PetAlert?
    @Published private(set) var confirmation: PetDestructiveConfirmation?
    @Published private(set) var visible = false
    @Published private(set) var quiet = false
    @Published private(set) var ambientMood = PetMood.normal
    @Published var excludedApps: Set<String> {
        didSet {
            defaults.set(excludedApps.sorted(), forKey: "desktopPet.excludedApps")
            for kind in enabled where kind.clipboardSource { restart(kind) }
            invalidate(.manual)
        }
    }
    @Published var breakMinutes: Int {
        didSet {
            defaults.set(breakMinutes, forKey: "desktopPet.breakMinutes")
            restart(.breakTime)
        }
    }
    @Published var seconds: Int {
        didSet {
            defaults.set(seconds, forKey: "desktopPet.seconds")
            dismissalDeadline = nil
            dismissalRemaining = .seconds(seconds)
            scheduleDismissal()
        }
    }
    @Published var schedule: PetQuietHours {
        didSet {
            defaults.set(try? JSONEncoder().encode(schedule), forKey: "desktopPet.quietHours")
            updateEnvironment()
        }
    }
    private var monitors: [PetAlertKind: any PetAlertMonitor] = [:]
    private struct Pending {
        let alert: PetAlert
        let remaining: Duration?
        let replay: Bool
    }
    private var queue: [Pending] = []
    private var timer: Task<Void, Never>?
    // Preserve time on screen across hover, capture, mail and priority interruptions.
    private var dismissalDeadline: ContinuousClock.Instant?
    private var dismissalRemaining: Duration = .zero
    private var snoozed: [UUID: (PetAlertKind, Task<Void, Never>)] = [:]
    private var paused = false
    @Published private(set) var hovering = false
    private let environment = PetEnvironment()
    enum Request {
        case tool(SidebarDestination, @MainActor () -> Void), ssh(String), terminal(URL), draft(String)
    }
    /// A rejected handoff can offer the original button again. Never run it automatically
    /// when an unrelated sheet closes, or confuse two overlapping asynchronous actions.
    private typealias ActionContext = (alert: PetAlert, action: PetAlertAction)
    @TaskLocal private static var actionContext: ActionContext?
    private var pendingRequest: (request: Request, context: ActionContext?)?
    private let showWorkspace: @MainActor () -> Void
    private static let enabledKey = "desktopPet.alerts"

    init(defaults: UserDefaults, showWorkspace: @escaping @MainActor () -> Void = {
        AppVisibilityController.shared.showMainWindow()
        NotificationCenter.default.post(name: .petRequest, object: nil)
    }, factory: Factory? = nil) {
        self.defaults = defaults
        self.showWorkspace = showWorkspace
        options = PetPreferences.load(from: defaults)
        mutedUntil = (defaults.object(forKey: "desktopPet.mutedUntil") as? Date).flatMap { $0 > .now ? $0 : nil }
        self.factory = factory ?? Self.monitor
        enabled = Set((defaults.stringArray(forKey: Self.enabledKey) ?? []).compactMap(PetAlertKind.init))
        excludedApps = Set(defaults.stringArray(forKey: "desktopPet.excludedApps") ?? [])
        breakMinutes = (defaults.object(forKey: "desktopPet.breakMinutes") as? Int).map { min(180, max(5, $0)) } ?? 60
        seconds = (defaults.object(forKey: "desktopPet.seconds") as? Int).map { min(60, max(3, $0)) } ?? 8
        schedule = defaults.data(forKey: "desktopPet.quietHours").flatMap {
            try? JSONDecoder().decode(PetQuietHours.self, from: $0)
        } ?? PetQuietHours()
        restoreMissed()
    }

    private static func monitor(_ kind: PetAlertKind, _ sink: PetAlertSink) -> (any PetAlertMonitor)? {
        switch kind {
        case .downloads, .screenshots: PetFileMonitor(kind: kind, sink: sink)
        case .clipboard, .qr, .multiline, .code: PetClipboardMonitor(kind: kind, sink: sink)
        case .duplicates, .screenshotClutter, .desktopClutter, .downloadBacklog, .largeDownloads:
            PetFolderInsightMonitor(kind: kind, sink: sink)
        case .weatherRain, .weatherSun, .christmas, .springFestival, .birthday, .petting, .multiTap, .randomIdle, .personality, .dailyPet, .customPet:
            PetStyleMonitor(kind: kind, sink: sink)
        case .cpu, .memory, .thermal, .headphoneBattery, .externalSpace:
            PetDeviceMonitor(kind: kind, sink: sink)
        case .calendar, .reminders: PetScheduleMonitor(kind: kind, sink: sink)
        case .battery, .unplugged, .disk, .volume, .network, .wifiRestored, .headphones, .microphone, .camera, .display, .breakTime:
            PetSystemMonitor(kind: kind, sink: sink)
        case .codex, .xen, .autoArchive, .servers, .aiApproval, .aiActivity, .transferProgress, .serviceReady, .portConflict,
             .dependencyInstall, .pythonReady, .docker, .git, .githubActions, .sshRecovered, .transferNearEnd:
            PetTaskMonitor(kind: kind, sink: sink)
        default: nil // Posted by the producing tool, Shortcuts, or PetEnvironment.
        }
    }

    func isEnabled(_ kind: PetAlertKind) -> Bool { visible && enabled.contains(kind) }

    var revealsDetails: Bool {
        options.showsDetails && !options.privateMode && !quiet && !focused
    }

    func displayedTitle(for alert: PetAlert) -> String {
        revealsDetails ? alert.title : alert.safeTitle
    }

    func displayedDetail(for alert: PetAlert) -> String {
        revealsDetails ? alert.detail : alert.safeDetail
    }

    @discardableResult
    func requestDestructiveConfirmation(_ request: PetDestructiveConfirmation) -> Bool {
        guard !quiet, confirmation == nil else { return false }
        confirmation = request
        return true
    }

    @discardableResult
    private func confirmDestructive(_ request: PetDestructiveConfirmation) -> PetDestructiveDecision {
        guard !quiet else {
            cancelDestructiveConfirmation()
            return .cancelled
        }
        if confirmation == request {
            confirmation = nil
            return .confirmed
        }
        guard confirmation == nil else { return .cancelled }
        confirmation = request
        return .requested
    }

    func cancelDestructiveConfirmation(for subject: PetDestructiveSubject? = nil) {
        guard subject == nil || confirmation?.subject == subject else { return }
        if confirmation != nil { confirmation = nil }
    }

    func setEnabled(_ kind: PetAlertKind, _ value: Bool) {
        guard enabled.contains(kind) != value else { return }
        if value { enabled.insert(kind) } else { enabled.remove(kind) }
        defaults.set(enabled.map(\.rawValue).sorted(), forKey: Self.enabledKey)
        restart(kind)
        companion.update()
        if [.idle, .night, .music].contains(kind) { updateEnvironment() }
    }

    func setPetVisible(_ value: Bool, preservingMissed: Bool = false) {
        guard visible != value else { return }
        visible = value
        refreshMute()
        companion.update()
        updateEnvironment()
        if value {
            for kind in PetAlertKind.allCases where enabled.contains(kind) { start(kind) }
        } else {
            networkAlerts?.forgetDeliveries()
            for monitor in monitors.values { monitor.stop() }
            monitors.removeAll()
            activities.removeAll()
            activity = nil
            statuses.removeAll()
            for (_, task) in snoozed.values { task.cancel() }
            snoozed.removeAll()
            clear(preservingMissed: preservingMissed)
            paused = false
        }
    }

    private func updateEnvironment() {
        environment.update(visible: visible, schedule: schedule, kinds: enabled) { [weak self] quiet, mood in
            guard let self else { return }
            scheduledQuiet = quiet
            updateQuiet()
            if ambientMood != mood { ambientMood = mood }
        }
    }

    func endIdleNap() {
        if ambientMood == .idle { ambientMood = .normal }
    }

    private func start(_ kind: PetAlertKind) {
        guard isEnabled(kind), let monitor = factory(kind, self) else { return }
        monitors[kind] = monitor
        monitor.start()
    }

    func restart(_ kind: PetAlertKind) {
        monitors.removeValue(forKey: kind)?.stop()
        statuses[kind] = nil
        invalidate(kind)
        start(kind)
    }

    func invalidate(_ kind: PetAlertKind) {
        if kind == .networkHealth { networkAlerts?.forgetDeliveries() }
        if pendingRequest?.context?.alert.kind == kind { pendingRequest = nil }
        if missed.contains(where: { $0.alert?.kind == kind }) {
            missed.removeAll { $0.alert?.kind == kind }
            persistMissed()
        }
        activities.removeAll { $0.kind == kind }
        selectActivity()
        queue.removeAll { $0.alert.kind == kind }
        if notice?.kind == kind { advance() }
        for (id, entry) in snoozed where entry.0 == kind {
            entry.1.cancel()
            snoozed.removeValue(forKey: id)
        }
    }

    func status(_ kind: PetAlertKind, _ message: String?) {
        guard isEnabled(kind), statuses[kind] != message else { return }
        statuses[kind] = message
    }

    /// Mail and interactive capture temporarily own the screen. A quiet period drops events entirely.
    @discardableResult
    func setPaused(_ value: Bool) -> Bool {
        guard value != paused else { return false }
        paused = value
        if value {
            hovering = false
            cancelDestructiveConfirmation()
        }
        if !value, let notice, !notice.isValid() { advance(); return true }
        scheduleDismissal()
        return false
    }

    func hover(_ inside: Bool, id: UUID) {
        guard notice?.id == id, hovering != inside else { return }
        hovering = inside
        if !inside, let current = notice, let first = queue.first,
           first.alert.kind.interactive || options.prioritize && first.alert.priority >= 4 && first.alert.priority > current.priority {
            queue.removeFirst()
            enqueue(current, interrupted: true)
            if first.alert.isValid() { resume(first) } else { advance() }
        } else { scheduleDismissal() }
    }

    func setActivity(_ kind: PetAlertKind, id: String, title: String?, fraction: Double? = nil,
                     open: SidebarDestination? = nil, mood: PetMood = .busy) {
        guard isEnabled(kind) || title == nil else { return }
        activities.removeAll { $0.kind == kind && $0.id == id }
        if let title {
            let progress = fraction.flatMap { $0.isFinite ? max(0, min(1, $0)) : nil }
            activities.append(PetActivity(kind: kind, id: id, title: title, fraction: progress, open: open, mood: mood))
            if activities.count > 32 { activities.removeFirst() }
        }
        selectActivity()
    }

    private func selectActivity() {
        // Frequent clock ticks must not steal the indicator from an ongoing task.
        let next = activities.last { $0.kind == .transferProgress }
            ?? activities.last { $0.kind != .focus && $0.kind != .countdown }
            ?? activities.last { $0.kind == .focus } ?? activities.last
        guard activity != next else { return }
        if let current = activity, let next, next.kind == .transferProgress, current.kind == next.kind,
           current.id == next.id, current.open == next.open, current.mood == next.mood,
           current.description == next.description { return }
        activity = next
    }

    func mute(until date: Date?) {
        mutedUntil = date
        defaults.set(date, forKey: "desktopPet.mutedUntil")
        refreshMute()
    }

    func refreshMute() {
        muteTask?.cancel()
        muteTask = nil
        if let date = mutedUntil, date <= .now {
            mutedUntil = nil
            defaults.removeObject(forKey: "desktopPet.mutedUntil")
        }
        updateQuiet()
        guard visible, let date = mutedUntil else { return }
        muteTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled { self?.refreshMute() }
        }
    }

    private func updateQuiet() {
        let value = visible && (scheduledQuiet || mutedUntil != nil)
        guard quiet != value else { return }
        if value { clear() }
        quiet = value
    }

    func refreshFocus() {
        let value = visible && options.importantOnly && companion.isFocusing
        guard value != focused else { return }
        focused = value
        if value {
            cancelDestructiveConfirmation()
            queue.removeAll { $0.alert.priority < 4 }
            if let notice, notice.priority < 4 { advance() }
        }
    }

    func clearMissed() {
        if !missed.isEmpty { missed = [] }
        persistMissed()
    }
    func clearMissedMail() { pruneMail(unread: []) }
    func pruneMail(unread: Set<Int>) {
        let keep = missed.filter { entry in
            if case .message(let message) = entry.mail { return unread.contains(message.id) }
            return true
        }
        if keep.count != missed.count {
            missed = keep
            persistMissed()
        }
    }

    func remember(alert: PetAlert? = nil, mail: PetMailAlerts.Notice? = nil, now: Date = .now) {
        guard visible, !quiet, options.keepMissed else { return }
        if let alert {
            guard alert.rememberable, isEnabled(alert.kind), alert.isValid() else { return }
        } else { guard case .message = mail else { return } }
        missed.removeAll { item in
            if let mail { return item.mail == mail }
            return item.alert?.id == alert?.id
        }
        missed.insert(PetMissed(date: now, alert: alert, mail: mail), at: 0)
        if missed.count > 8 { missed.removeLast() }
        persistMissed()
        scheduleCleanup()
    }

    func forget(_ id: UUID) {
        missed.removeAll { $0.id == id }
        persistMissed()
    }

    func replay(_ id: UUID, mail: PetMailAlerts) async {
        pruneInvalid()
        guard !quiet, !hovering, let item = missed.first(where: { $0.id == id }) else { return }
        if let letter = item.mail {
            if !focused, await mail.replay(letter) { forget(id) }
            else if !focused, !(await mail.isDeliverable(letter)) { forget(id) }
        } else if let alert = item.alert, (!focused || alert.priority >= 4), isEnabled(alert.kind) {
            forget(id)
            if let notice { enqueue(notice, interrupted: true) }
            show(alert, replay: true)
        }
    }

    func pruneInvalid(now: Date = .now) {
        queue.removeAll { !$0.alert.isValid() }
        let remaining = missed.filter { now.timeIntervalSince($0.date) < 600 && ($0.alert?.isValid() ?? true) }
        if remaining.count != missed.count {
            missed = remaining
            persistMissed()
        }
        if let notice, !notice.isValid() { advance() }
    }

    private func scheduleCleanup() {
        guard visible, cleanup == nil, notice != nil || !missed.isEmpty else { return }
        cleanup = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self else { return }
                pruneInvalid()
                if notice == nil && missed.isEmpty { cleanup = nil; return }
            }
        }
    }

    func post(_ alert: PetAlert) {
        guard isEnabled(alert.kind), !quiet, !focused || alert.priority >= 4, alert.isValid() else { return }
        if let notice, !notice.isValid() { advance() }
        if alert.kind.clipboardSource {
            queue.removeAll { $0.alert.kind.clipboardSource }
            if notice?.kind.clipboardSource == true { show(alert); return }
        }
        guard let notice else { show(alert); return }
        if !hovering && (alert.kind.interactive || options.prioritize && alert.priority >= 4 && alert.priority > notice.priority) {
            enqueue(notice, interrupted: true)
            show(alert)
        } else if !combineFiles(alert) { enqueue(alert) }
    }

    private func enqueue(_ item: PetAlert, interrupted: Bool = false) {
        let index = queue.firstIndex {
            if !options.prioritize { return interrupted }
            return interrupted ? $0.alert.priority <= item.priority : $0.alert.priority < item.priority
        } ?? queue.endIndex
        queue.insert(Pending(alert: item, remaining: interrupted ? timeLeft : nil, replay: interrupted && replaying), at: index)
        if queue.count > 16 {
            // A recovered server or a completed approval can expire between periodic cleanups.
            queue.removeAll { !$0.alert.isValid() }
            guard queue.count > 16 else { return }
            // Prefer unfinished, already visible items over other items of the same priority.
            let lowest = options.prioritize ? queue.map(\.alert.priority).min() : nil
            let candidates = queue.indices.filter { lowest == nil || queue[$0].alert.priority == lowest }
            let eviction = candidates.first { queue[$0].remaining == nil } ?? candidates.last ?? 0
            queue.remove(at: eviction)
        }
    }

    /// Keep the visible file's actions in place. Collapse the waiting burst into a non-destructive entry.
    private func combineFiles(_ item: PetAlert) -> Bool {
        let kind = item.kind
        guard item.mood != .failure, (kind == .downloads && options.merge) || (kind == .screenshots && options.mergeScreenshots) else { return false }
        let batch = queue.filter { $0.remaining == nil }.map(\.alert).filter {
            $0.kind == kind && $0.mood != .failure && item.created.timeIntervalSince($0.created) < 8
        }
        let count = batch.reduce(item.fileCount) { $0 + $1.fileCount }
        guard count >= 3 else { return false }
        let ids = Set(batch.map(\.id))
        queue.removeAll { ids.contains($0.alert.id) }
        let files = Array((batch.flatMap(\.files) + item.files).suffix(PetFileBatch.maxItems))
        let folder = files.first?.url.deletingLastPathComponent() ?? (try? self.folder(kind))
        var actions = [PetAlertAction("打开文件夹") {
            guard let folder, NSWorkspace.shared.open(folder) else { throw PetFileError.changed }
        }]
        if !files.isEmpty {
            actions.append(PetAlertAction("预览整理…") {
                let available = await Task.detached(priority: .utility) { files.filter(\.current) }.value
                guard !available.isEmpty else { throw PetFileError.changed }
                try await PetFileBatch.organize(available)
            })
        }
        let title = kind == .downloads ? "\(count) 个文件下载完成" : "已保存 \(count) 张截图"
        enqueue(PetAlert(kind: kind, title: title, detail: folder?.lastPathComponent ?? "", actions: actions,
                         fileCount: count, files: files, isValid: {
            if !files.isEmpty { return files.contains(where: \.current) }
            return folder.map { FileManager.default.fileExists(atPath: $0.path) } ?? true
        }))
        return true
    }

    func snooze(_ alert: PetAlert, minutes: Int) {
        guard isEnabled(alert.kind), (1...1440).contains(minutes) else { return }
        snoozed[alert.id]?.1.cancel()
        snoozed[alert.id] = (alert.kind, Task { [weak self] in
            do { try await Task.sleep(for: .seconds(minutes * 60)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.snoozed[alert.id] = nil
            self?.post(alert)
        })
    }

    func respond(to id: UUID, action index: Int? = nil) {
        guard !paused, !quiet, let alert = notice, alert.id == id else { return }
        guard let index, alert.actions.indices.contains(index) else {
            cancelDestructiveConfirmation()
            advance()
            return
        }
        let action = alert.actions[index]
        if action.destructive {
            guard isEnabled(alert.kind), alert.isValid() else {
                cancelDestructiveConfirmation()
                advance()
                return
            }
            guard confirmation == nil else { return }
            _ = requestDestructiveConfirmation(Self.destructiveConfirmation(for: alert, action: action, index: index))
            return
        } else {
            guard confirmation == nil else { return }
        }
        guard isEnabled(alert.kind), !quiet, alert.isValid(), notice?.id == alert.id else {
            cancelDestructiveConfirmation()
            if notice?.id == alert.id { advance() }
            return
        }
        cancelDestructiveConfirmation()
        run(action, for: alert)
    }

    func confirmDestructiveAction(to id: UUID, action index: Int) {
        guard !paused, !quiet, let alert = notice, alert.id == id,
              alert.actions.indices.contains(index) else { return }
        let action = alert.actions[index]
        let request = Self.destructiveConfirmation(for: alert, action: action, index: index)
        guard action.destructive, confirmation == request else { return }
        guard isEnabled(alert.kind), alert.isValid(), notice?.id == alert.id else {
            cancelDestructiveConfirmation()
            if notice?.id == alert.id { advance() }
            return
        }
        guard confirmDestructive(request) == .confirmed else { return }
        run(action, for: alert)
    }

    private static func destructiveConfirmation(for alert: PetAlert, action: PetAlertAction,
                                                  index: Int) -> PetDestructiveConfirmation {
        PetDestructiveConfirmation(
            subject: .alert(id: alert.id, actionIndex: index),
            title: "确认\(action.title)？",
            detail: "此操作会立即执行，并再次核对当前目标。取消或超时不会执行。"
        )
    }

    private func run(_ action: PetAlertAction, for alert: PetAlert) {
        advance()
        // Copy actions must reserve the pasteboard on this click, before another event can run.
        Task.immediate { [weak self] in
            guard let self, isEnabled(alert.kind), !quiet, alert.isValid() else { return }
            do {
                try await Self.$actionContext.withValue((alert, action)) { try await action.run() }
            }
            catch is CancellationError { return }
            catch {
                if alert.kind.clipboardSource && !alert.isValid() { return }
                post(PetAlert(kind: alert.kind, title: "操作未完成", detail: error.localizedDescription,
                              symbol: "exclamationmark.triangle.fill", mood: .failure))
            }
        }
    }

    private func clear(preservingMissed: Bool = false) {
        pendingRequest = nil
        queue.removeAll()
        if !preservingMissed { clearMissed() }
        cancelDestructiveConfirmation()
        cleanup?.cancel()
        cleanup = nil
        if notice != nil { show(nil) }
    }

    private func advance() {
        cancelDestructiveConfirmation()
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if next.alert.isValid() { resume(next); return }
        }
        show(nil)
    }

    var isReplaying: Bool { replaying && notice != nil }
    private var replaying = false
    private var timeLeft: Duration {
        dismissalDeadline.map { max(.zero, $0 - .now) } ?? dismissalRemaining
    }

    private func resume(_ item: Pending) {
        show(item.alert, replay: item.replay, remaining: item.remaining)
    }

    private func show(_ alert: PetAlert?, replay: Bool = false, remaining: Duration? = nil) {
        if notice?.id != alert?.id { cancelDestructiveConfirmation() }
        dismissalDeadline = nil
        dismissalRemaining = remaining ?? .seconds(seconds)
        replaying = replay
        hovering = false
        notice = alert
        scheduleCleanup()
        scheduleDismissal()
    }

    private func scheduleDismissal() {
        timer?.cancel()
        timer = nil
        dismissalRemaining = timeLeft
        dismissalDeadline = nil
        guard let notice, !paused, !hovering else { return }
        let deadline = ContinuousClock.now + dismissalRemaining
        dismissalDeadline = deadline
        timer = Task { [weak self, id = notice.id] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self, let current = self.notice, current.id == id, !paused, !hovering else { return }
            if !replaying { remember(alert: current) }
            advance()
        }
    }

    func open(_ tool: SidebarDestination, perform: @escaping @MainActor () -> Void = {}) { request(.tool(tool, perform)) }
    func draftAI(_ text: String) { request(.draft(text)) }
    func connectSSH(_ host: String) { request(.ssh(host)) }
    func openTerminal(in directory: URL) { request(.terminal(directory)) }

    private func request(_ request: Request) {
        pendingRequest = (request, Self.actionContext)
        showWorkspace()
    }

    func takeRequest(blocked: Bool = false) -> Request? {
        guard let pending = pendingRequest else { return nil }
        pendingRequest = nil
        if let alert = pending.context?.alert {
            guard isEnabled(alert.kind), !quiet, alert.isValid() else { return nil }
        }
        if blocked {
            if let (alert, action) = pending.context {
                post(PetAlert(kind: alert.kind, title: "请先完成寸空间中的编辑", detail: "关闭弹窗后可再次点击「\(action.title)」。",
                              mood: .failure, actions: [action], isValid: alert.isValid))
            } else { NSSound.beep() }
            return nil
        }
        return pending.request
    }

    func addWebsite(_ url: URL) throws {
        guard let repository, let host = url.host, ["https", "http"].contains(url.scheme?.lowercased()) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try repository.addPetWebsite(host: host, url: url)
    }

    private static let copyMarker = NSPasteboard.PasteboardType("vip.lylab.inchspace.pet-copy")
    static func isOwnCopy(_ pasteboard: NSPasteboard) -> Bool { pasteboard.types?.contains(copyMarker) == true }
    func copy(_ text: String) { copyObject(text as NSString) }
    func copy(_ image: NSImage) { copyObject(image) }
    func copyObject(_ object: NSPasteboardWriting, to board: NSPasteboard = .general) {
        board.clearContents()
        if board.writeObjects([object]) { board.setData(Data(), forType: Self.copyMarker) }
    }

    private func restoreMissed() {
        guard options.keepMissed, let data = defaults.data(forKey: Self.missedStorageKey),
              let stored = try? JSONDecoder().decode([PetMissedSummary].self, from: data) else { return }
        let cutoff = Date().addingTimeInterval(-600)
        let current = stored.filter { $0.date > cutoff && enabled.contains($0.kind) }
        missed = Array(current.prefix(8)).map(PetMissed.init(summary:))
        if current.count != stored.count { persistMissed() }
    }

    private func persistMissed() {
        guard options.keepMissed else {
            defaults.removeObject(forKey: Self.missedStorageKey)
            return
        }
        let summaries = missed.compactMap(\.summary)
        guard !summaries.isEmpty else {
            defaults.removeObject(forKey: Self.missedStorageKey)
            return
        }
        defaults.set(try? JSONEncoder().encode(summaries), forKey: Self.missedStorageKey)
    }
}

extension Notification.Name {
    static let petRequest = Notification.Name("inchspace.petRequest")
}
