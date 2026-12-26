import AppKit
import Combine
import SwiftUI

enum PetSize: String, CaseIterable {
    case small, medium, large

    nonisolated var title: String {
        switch self {
        case .small: "小"
        case .medium: "中"
        case .large: "大"
        }
    }

    var dimensions: CGSize {
        switch self {
        case .small: CGSize(width: 90, height: 84)
        case .medium: CGSize(width: 120, height: 112)
        case .large: CGSize(width: 150, height: 140)
        }
    }
}

extension PetOutputKind {
    var title: String {
        switch self {
        case .headphones: "耳机"
        case .speaker: "扬声器"
        case .unknown: "类型未知"
        }
    }

    var symbol: String {
        switch self {
        case .headphones: "headphones"
        case .speaker: "hifispeaker.fill"
        case .unknown: "waveform"
        }
    }
}

@MainActor
protocol PetOutputMonitoring {
    func start(_ onChange: @escaping @MainActor (PetAudioOutput) -> Void)
    func stop()
}

extension PetAudioMonitor: PetOutputMonitoring {}

/// The page preview and the floating pet share one subscription, independent of the main window's lifetime.
@MainActor
final class DesktopPetController: ObservableObject {
    static let shared = DesktopPetController(alerts: .shared)
    let mailAlerts: PetMailAlerts
    let alerts: PetAlertSink

    @Published private(set) var isEnabled: Bool
    @Published private(set) var output = PetAudioOutput.unavailable
    @Published var showsAudio: Bool {
        didSet {
            defaults.set(!showsAudio, forKey: "desktopPet.hideAudio")
            updateMonitoring()
            updatePanel()
        }
    }
    @Published var character: PetCharacter {
        didSet {
            defaults.set(character.rawValue, forKey: "desktopPet.character")
            greet()
        }
    }
    @Published var size: PetSize {
        didSet {
            defaults.set(size.rawValue, forKey: "desktopPet.size")
            updatePanel()
        }
    }
    @Published private var overrides: [String: String]

    var deviceOverride: PetOutputKind? {
        get {
            guard let uid = output.uid, let value = overrides[uid] else { return nil }
            return PetOutputKind(rawValue: value)
        }
        set {
            guard let uid = output.uid else { return }
            overrides[uid] = newValue?.rawValue
            defaults.set(overrides, forKey: "desktopPet.overrides")
            updatePanel()
        }
    }

    var accessory: PetOutputKind { showsAudio ? deviceOverride ?? output.kind : .unknown }

    private let defaults: UserDefaults
    private let monitor: any PetOutputMonitoring
    private var monitoring = false
    private var pageVisible = false
    private(set) var panel: DesktopPetPanel?
    private var mailBubble: PetMailBubble?
    private var subscriptions: Set<AnyCancellable> = []
    private var mood = PetMood.normal
    private var showingMail: PetMailAlerts.Notice?
    private var showingAlert: UUID?
    private var showingConfirmation: PetDestructiveConfirmation?
    private var greeting = 0

    init(defaults: UserDefaults = .standard, monitor: (any PetOutputMonitoring)? = nil,
         mailClient: any PetMailClient = AppleMailClient(), alerts: PetAlertSink? = nil) {
        self.defaults = defaults
        self.monitor = monitor ?? PetAudioMonitor()
        let resolvedAlerts = alerts ?? PetAlertSink(defaults: defaults)
        self.alerts = resolvedAlerts
        mailAlerts = PetMailAlerts(defaults: defaults, client: mailClient, confirmationSink: resolvedAlerts)
        isEnabled = defaults.bool(forKey: "desktopPet.enabled")
        showsAudio = !defaults.bool(forKey: "desktopPet.hideAudio")
        character = PetCharacter(rawValue: defaults.string(forKey: "desktopPet.character") ?? "") ?? .maltese
        size = PetSize(rawValue: defaults.string(forKey: "desktopPet.size") ?? "") ?? .medium
        overrides = defaults.dictionary(forKey: "desktopPet.overrides") as? [String: String] ?? [:]
    }

    func choose(_ pet: PetCharacter) {
        alerts.setEnabled(.dailyPet, false)
        alerts.setEnabled(.customPet, false)
        character = pet
    }

    func start() {
        guard isEnabled, panel == nil else { return }
        greeting = 0
        updateMonitoring()
        let window = DesktopPetPanel(defaults: defaults,
            onTap: { [weak self] in if let self { run(alerts.options.tap) } },
            onHide: { [weak self] in self?.setEnabled(false) },
            onSettings: { [weak self] in self?.alerts.open(.desktopPet) })
        panel = window
        window.shouldMove = { [weak self] in
            guard let self else { return false }
            return !alerts.quiet && showingMail == nil && showingAlert == nil && feedback == nil && !menuOpen
        }
        window.configure(menu: { [weak self] in self?.makeMenu() },
                         tap: { [weak self] count, point in self?.tapped(count: count, point: point) },
                         hover: { [weak self] inside in self?.petting(inside) })
        alerts.setPetVisible(true)
        mailAlerts.onUnreadChange = { [weak alerts] in alerts?.pruneMail(unread: $0) }
        mailAlerts.onTimeout = { [weak alerts] notice in alerts?.remember(mail: notice) }
        mailAlerts.onHoverChange = { [weak self] _ in self?.scheduleUpdate() }
        alerts.$seconds.sink { [weak mailAlerts] in mailAlerts?.setDuration(seconds: $0) }.store(in: &subscriptions)
        alerts.$options.sink { [weak mailAlerts] in mailAlerts?.mergeEnabled = $0.mergeMail }.store(in: &subscriptions)
        mailAlerts.$isEnabled.sink { [weak alerts] enabled in if !enabled { alerts?.clearMissedMail() } }.store(in: &subscriptions)
        alerts.$quiet.combineLatest(alerts.$focused).map { !$0 && !$1 }.removeDuplicates()
            .sink { [weak mailAlerts] value in mailAlerts?.setPetVisible(value) }.store(in: &subscriptions)
        // Combine delivers @Published before didSet. Read one coherent snapshot on the next run-loop turn.
        for publisher in [alerts.objectWillChange, mailAlerts.objectWillChange, alerts.style.objectWillChange] {
            publisher.sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &subscriptions)
        }
        ScreenTranslationController.shared.$isCapturing.sink { [weak self] capturing in
            self?.refresh(capturing: capturing)
        }.store(in: &subscriptions)
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.didWakeNotification)
            .merge(with: NotificationCenter.default.publisher(for: .NSSystemClockDidChange))
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.alerts.refreshMute()
                self?.alerts.pruneInvalid()
                self?.scheduleUpdate()
            }.store(in: &subscriptions)
    }

    private var pendingRefresh = false
    private func scheduleUpdate() {
        guard !pendingRefresh else { return }
        pendingRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            pendingRefresh = false
            refresh(capturing: ScreenTranslationController.shared.isCapturing)
        }
    }

    private func refresh(capturing: Bool) {
        guard let panel else { return }
        mailAlerts.setCapturing(capturing)
        let alert = alerts.notice
        let urgent = alert.map { $0.kind.interactive || alerts.options.prioritize && $0.priority >= 4 } ?? false
        let holdMail = !mailAlerts.hovering && (urgent || alerts.hovering || alerts.isReplaying)
        mailAlerts.setHeld(holdMail)
        let mail = holdMail ? nil : mailAlerts.notice
        alerts.setPaused(capturing || mail != nil)
        if capturing {
            showingMail = nil
            showingAlert = nil
            mailBubble?.dismiss()
            panel.orderOut(nil)
            return
        }
        let active = mail == nil ? alerts.notice : nil
        let privacy = alerts.options.privateMode
        let detailsVisible = alerts.revealsDetails
        let confirmation = alerts.confirmation
        let changed = showingMail != mail || showingAlert != active?.id || privateDisplay != privacy
            || detailsDisplay != detailsVisible || showingConfirmation != confirmation
        privateDisplay = privacy
        detailsDisplay = detailsVisible
        showingConfirmation = confirmation
        showingMail = mail
        showingAlert = active?.id
        mood = mail != nil ? .letter : (active?.displayMood ?? feedback ?? displayedActivity?.mood ?? alerts.ambientMood)
        if changed && (mail != nil || active != nil) { greeting += 1 }
        updatePanel()
        panel.updateBehavior(sink: alerts)
        if !panel.isVisible { panel.orderFrontRegardless() }
        guard changed else { return }
        guard mail != nil || active != nil else { mailBubble?.dismiss(); return }
        let bubble = mailBubble ?? PetMailBubble(pet: panel)
        mailBubble = bubble
        let hover: (Bool) -> Void = { [weak mailAlerts] inside in if let mail { mailAlerts?.hover(inside, notice: mail) } }
        switch mail {
        case .message(let message):
            let action: (PetMailAction) -> Void = { [weak mailAlerts] in mailAlerts?.respond($0, to: message) }
            if privacy {
                bubble.showIcon("envelope.fill", hover: hover) { action(.dismiss) }
            } else {
                let confirmed = confirmation?.subject == .mail(message) ? confirmation : nil
                bubble.show(message, detailsVisible: detailsVisible, confirmation: confirmed, onHover: hover,
                            onCancelTrash: { [weak mailAlerts] in mailAlerts?.cancelTrashConfirmation(message) },
                            onConfirmTrash: { [weak mailAlerts] in mailAlerts?.confirmTrash(message) },
                            onAction: action)
            }
        case .summary(let summary):
            let action: (PetMailAction) -> Void = { [weak mailAlerts] in mailAlerts?.respond($0, to: summary) }
            if privacy { bubble.showIcon("envelope.fill", hover: hover) { action(.dismiss) } }
            else { bubble.show(summary, detailsVisible: detailsVisible, onHover: hover, onAction: action) }
        case .error(let text):
            if privacy {
                bubble.showIcon("exclamationmark.triangle", hover: hover) { [weak mailAlerts] in mailAlerts?.dismissError(text) }
            } else { bubble.showError(text, onHover: hover) }
        case nil:
            if let active { bubble.show(active, sink: alerts) }
        }
    }

    private var displayedActivity: PetActivity? {
        guard alerts.visible, !alerts.quiet, !alerts.options.privateMode else { return nil }
        return alerts.revealsDetails ? alerts.activity : alerts.activity?.redacted
    }
    private var privateDisplay = false
    private var detailsDisplay = false
    private var feedback: PetMood?
    private var resetFeedback: Task<Void, Never>?
    private var clickWork: Task<Void, Never>?
    var menuOpen = false

    private func petting(_ inside: Bool) {
        guard inside, alerts.isEnabled(.petting) else { return }
        express(.heart)
    }

    private func express(_ reaction: PetMood) {
        resetFeedback?.cancel()
        feedback = reaction
        greet()
        scheduleUpdate()
        resetFeedback = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.feedback = nil
            self?.scheduleUpdate()
        }
    }

    private func tapped(count: Int, point: CGPoint) {
        clickWork?.cancel()
        guard let panel else { return }
        let size = panel.frame.size
        if !alerts.missed.isEmpty && point.x >= size.width - 28 && point.y >= size.height - 28 {
            showMissed(at: point)
            return
        }
        if let activity = displayedActivity, point.x <= 34, point.y >= size.height - 34 {
            if [.transferProgress, .aiActivity].contains(activity.kind) { PetTaskSources.shared.open(activity, sink: alerts) }
            else if let tool = activity.open {
                alerts.open(tool) { [weak self] in
                    if tool == .desktopPet { self?.defaults.set(PetSettingsTab.focus.rawValue, forKey: "desktopPet.tab") }
                }
            } else if [.cpu, .memory, .thermal].contains(activity.kind),
                      let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        let triple = alerts.isEnabled(.multiTap)
        if count >= 3 && triple { express(.playful); return }
        let double = alerts.options.doubleTap != .none
        let shortcut = count >= 2 && double ? alerts.options.doubleTap : alerts.options.tap
        guard triple || (double && count == 1) else { run(shortcut); return }
        clickWork = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
            self?.run(shortcut)
        }
    }

    func run(_ item: PetShortcut) {
        guard isEnabled, alerts.available(item) else { return }
        switch item {
        case .greet: greet()
        case .launchpad: alerts.open(.workspace)
        case .translate: ScreenTranslationController.shared.capture()
        case .clipboard: PetDropHandler.clipboard(sink: alerts)
        case .terminal: alerts.open(.terminal)
        case .chat: alerts.open(.aiChat)
        case .focus: toggleClock(.focus, minutes: alerts.options.focusMinutes)
        case .countdown: toggleClock(.countdown, minutes: alerts.options.countdownMinutes)
        case .privacy: alerts.options.privateMode.toggle()
        case .settings: alerts.open(.desktopPet)
        case .hide: setEnabled(false)
        case .none, .mute, .character, .posture, .favorites: break
        }
    }

    private func toggleClock(_ kind: PetAlertKind, minutes: Int) {
        if alerts.companion.sessions[kind] != nil { alerts.companion.end(kind) }
        else { alerts.companion.begin(kind, minutes: minutes) }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: "desktopPet.enabled")
        if enabled {
            start()
        } else {
            stopPet()
            updateMonitoring()
        }
    }

    func prepareForTermination() {
        stopPet(preservingMissed: true)
        if monitoring { monitor.stop(); monitoring = false }
    }

    private func stopPet(preservingMissed: Bool = false) {
        subscriptions.removeAll()
        clickWork?.cancel()
        resetFeedback?.cancel()
        feedback = nil
        mailAlerts.onUnreadChange = nil
        mailAlerts.onTimeout = nil
        mailAlerts.onHoverChange = nil
        mailAlerts.setHeld(false)
        mailAlerts.setCapturing(false)
        mailAlerts.setPetVisible(false)
        alerts.setPetVisible(false, preservingMissed: preservingMissed)
        showingAlert = nil
        showingMail = nil
        showingConfirmation = nil
        mood = .normal
        mailBubble?.dismiss()
        mailBubble = nil
        rendered = nil
        panel?.close()
        panel = nil
    }

    func setPageVisible(_ visible: Bool) {
        pageVisible = visible
        updateMonitoring()
    }

    func resetPosition() { panel?.resetPosition() }

    private func updateMonitoring() {
        let needed = showsAudio && (isEnabled || pageVisible)
        guard monitoring != needed else { return }
        monitoring = needed
        if monitoring {
            monitor.start { [weak self] output in
                guard let self else { return }
                self.output = output
                self.updatePanel()
            }
        } else {
            monitor.stop()
            output = .unavailable
        }
    }

    private func greet() {
        // A click ends an automatic nap before the next idle poll. A selected sleep pose is independent.
        alerts.endIdleNap()
        if mood == .idle { mood = alerts.ambientMood }
        greeting += 1
        updatePanel()
    }

    private struct Rendered: Equatable {
        let character: PetCharacter
        let size: PetSize
        let accessory: PetOutputKind
        let greeting: Int
        let mood: PetMood
        let activity: PetActivity?
        let missed: Bool
        let hint: String
    }
    private var rendered: Rendered?

    private func updatePanel() {
        guard let panel else { return }
        let activity = displayedActivity
        var hint = ""
        if alerts.options.hoverInfo && alerts.revealsDetails {
            let name = alerts.style.displayName(for: character, kinds: alerts.enabled)
            hint = [name, showsAudio ? "\(output.name)（\(accessory.title)）" : nil, activity?.description, alerts.quiet ? "免打扰中" : nil]
                .compactMap { $0 }.joined(separator: " · ")
        }
        let next = Rendered(character: character, size: size, accessory: accessory, greeting: greeting, mood: mood,
                            activity: activity, missed: !alerts.missed.isEmpty, hint: hint)
        guard next != rendered else { return }
        rendered = next
        let sprite = PetSprite(character: character, accessory: accessory, greeting: greeting, mood: mood, sink: alerts,
                               restingChanged: { [weak panel] in panel?.isResting = $0 })
        let pet = PetDesktopOverlay(sprite: sprite, activity: activity, missed: next.missed)
        panel.update(content: pet, size: size.dimensions, toolTip: hint)
    }
}

extension PetAlert {
    var displayMood: PetMood {
        if mood != .normal { return mood }
        switch kind {
        case .calendar, .reminders, .breakTime: return .alarm
        case .downloads: return .parcel
        default: return .normal
        }
    }
}
