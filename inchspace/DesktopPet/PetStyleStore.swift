import AppKit
import Combine

nonisolated enum PetPersonality: String, CaseIterable {
    case quiet = "安静", lively = "活泼", serious = "认真", lazy = "慵懒"

    var tempo: Double {
        switch self {
        case .quiet: 1.3
        case .lively: 0.8
        case .serious: 1
        case .lazy: 1.55
        }
    }
    var idleInterval: ClosedRange<Int> {
        switch self {
        case .quiet: 90...180
        case .lively: 25...55
        case .serious: 50...100
        case .lazy: 85...160
        }
    }
    var preference: PetIdleAction {
        switch self {
        case .quiet, .serious: .reading
        case .lively: .coffee
        case .lazy: .stretch
        }
    }
}

nonisolated enum PetIdleAction: CaseIterable, Equatable {
    case reading, coffee, stretch, sit, lie

    var posture: PetPosture {
        switch self {
        case .sit: .sit
        case .lie: .lie
        default: .automatic
        }
    }
}

nonisolated enum PetPosture: String, CaseIterable {
    case automatic, sit, lie, sleep

    var title: String {
        switch self {
        case .automatic: "自动"
        case .sit: "坐下"
        case .lie: "趴下"
        case .sleep: "睡觉"
        }
    }

    /// Alerts and interactions temporarily take precedence over a resting pose.
    func resolved(supportsRest: Bool, mood: PetMood, action: PetIdleAction?) -> Self {
        guard supportsRest else { return .automatic }
        switch mood {
        case .idle: return self == .sit ? .sit : .sleep
        case .night: return self == .automatic ? .sit : self
        case .normal: return self == .automatic ? action?.posture ?? .automatic : self
        case .music, .focus: return self
        default: return .automatic
        }
    }
}
nonisolated enum PetHoliday: Equatable { case birthday, christmas, springFestival }

nonisolated struct PetBirthday: Codable, Equatable {
    let month: Int
    let day: Int
    static func days(in month: Int) -> Int {
        switch month {
        case 2: 29
        case 4, 6, 9, 11: 30
        default: 31
        }
    }
    var valid: Bool { (1...12).contains(month) && (1...Self.days(in: month)).contains(day) }
}

nonisolated struct PetOutfit: Equatable {
    var sky = PetSky.none
    var holiday: PetHoliday?
    var personality: PetPersonality?
    var randomIdle = false
    var posture = PetPosture.automatic

    static func holiday(on date: Date, kinds: Set<PetAlertKind>, birthday: PetBirthday?,
                        timeZone: TimeZone = .autoupdatingCurrent) -> PetHoliday? {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = timeZone
        let today = gregorian.dateComponents([.month, .day], from: date)
        if kinds.contains(.birthday), let birthday, birthday.month == today.month, birthday.day == today.day { return .birthday }
        if kinds.contains(.christmas), today.month == 12, today.day == 24 || today.day == 25 { return .christmas }
        if kinds.contains(.springFestival) {
            var lunar = Calendar(identifier: .chinese)
            lunar.timeZone = timeZone
            let day = lunar.dateComponents([.month, .day, .isLeapMonth], from: date)
            if day.month == 1, day.isLeapMonth != true, (1...7).contains(day.day ?? 0) { return .springFestival }
        }
        return nil
    }
}

/// A single shared store backs the stage and the desktop. Enabling two weather
/// decorations still creates just one request stream, and none without a chosen city.
@MainActor
final class PetStyleStore: ObservableObject {
    private let defaults: UserDefaults
    private let library: PetCustomLibrary
    private let forecast: @Sendable (PetWeatherPlace) async throws -> PetSky
    private var active = Set<PetAlertKind>()
    private var calendarObserver = Set<AnyCancellable>()
    private var weatherTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private let order: [PetCharacter]
    @Published private(set) var today = Date()
    @Published var nickname: String {
        didSet { defaults.set(nickname, forKey: "desktopPet.nickname") }
    }
    @Published var personality: PetPersonality {
        didSet { defaults.set(personality.rawValue, forKey: "desktopPet.personality") }
    }
    @Published var posture: PetPosture {
        didSet { defaults.set(posture.rawValue, forKey: "desktopPet.posture") }
    }
    @Published var birthday: PetBirthday? {
        didSet { defaults.set(birthday.flatMap { try? JSONEncoder().encode($0) }, forKey: "desktopPet.birthday") }
    }
    @Published var favorites: Set<PetCharacter> {
        didSet { defaults.set(favorites.map(\.rawValue).sorted(), forKey: "desktopPet.favorites") }
    }
    @Published private(set) var records: [PetCustomRecord]
    @Published private(set) var selected: UUID?
    @Published private(set) var custom: PetCustomImage?
    @Published private(set) var customIssue: String?
    @Published private(set) var place: PetWeatherPlace?
    @Published private(set) var sky = PetSky.none
    @Published private(set) var weatherIssue: String?
    @Published private(set) var checkedAt: Date?

    init(defaults: UserDefaults, library: PetCustomLibrary = .init(),
         forecast: @escaping @Sendable (PetWeatherPlace) async throws -> PetSky = { try await PetWeather.current(at: $0) }) {
        self.defaults = defaults
        self.library = library
        self.forecast = forecast
        nickname = defaults.string(forKey: "desktopPet.nickname") ?? ""
        personality = defaults.string(forKey: "desktopPet.personality").flatMap(PetPersonality.init) ?? .lively
        posture = defaults.string(forKey: "desktopPet.posture").flatMap(PetPosture.init) ?? .automatic
        birthday = defaults.data(forKey: "desktopPet.birthday").flatMap { try? JSONDecoder().decode(PetBirthday.self, from: $0) }
            .flatMap { $0.valid ? $0 : nil }
        place = defaults.data(forKey: "desktopPet.weatherPlace").flatMap { try? JSONDecoder().decode(PetWeatherPlace.self, from: $0) }
            .flatMap { $0.valid ? $0 : nil }
        favorites = Set((defaults.stringArray(forKey: "desktopPet.favorites") ?? []).compactMap(PetCharacter.init))
        let saved = (defaults.stringArray(forKey: "desktopPet.dailyOrder") ?? []).compactMap(PetCharacter.init)
        order = saved.count == PetCharacter.allCases.count && Set(saved).count == saved.count ? saved : PetCharacter.allCases.shuffled()
        let records = defaults.data(forKey: "desktopPet.customRecords")
            .flatMap { try? JSONDecoder().decode([PetCustomRecord].self, from: $0) } ?? []
        self.records = records
        let selection = defaults.string(forKey: "desktopPet.customSelection").flatMap(UUID.init(uuidString:))
        selected = records.first { $0.id == selection }?.id ?? records.first?.id
    }

    deinit { weatherTask?.cancel(); loadTask?.cancel() }

    func start(_ kind: PetAlertKind) {
        guard active.insert(kind).inserted else { return }
        if kind == .customPet { loadSelection() }
        if kind == .dailyPet { defaults.set(order.map(\.rawValue), forKey: "desktopPet.dailyOrder") }
        if Self.dayKinds.contains(kind), calendarObserver.isEmpty {
            today = Date()
            for name in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange, .NSSystemClockDidChange] {
                NotificationCenter.default.publisher(for: name).receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in self?.today = Date() }.store(in: &calendarObserver)
            }
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
                .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.today = Date() }.store(in: &calendarObserver)
        }
        if Self.weatherKinds.contains(kind), weatherTask == nil { updateWeather() }
    }

    func stop(_ kind: PetAlertKind) {
        guard active.remove(kind) != nil else { return }
        if kind == .customPet { loadTask?.cancel(); loadTask = nil }
        if active.isDisjoint(with: Self.dayKinds) { calendarObserver.removeAll() }
        if Self.weatherKinds.contains(kind), active.isDisjoint(with: Self.weatherKinds) { updateWeather() }
    }

    private static let dayKinds: Set<PetAlertKind> = [.birthday, .christmas, .springFestival, .dailyPet]
    private static let weatherKinds: Set<PetAlertKind> = [.weatherRain, .weatherSun]

    func outfit(kinds: Set<PetAlertKind>) -> PetOutfit {
        let weather = (kinds.contains(.weatherRain) && sky == .rain) || (kinds.contains(.weatherSun) && sky == .sun)
        return PetOutfit(sky: weather ? sky : .none,
                         holiday: PetOutfit.holiday(on: today, kinds: kinds, birthday: birthday),
                         personality: kinds.contains(.personality) ? personality : nil,
                         randomIdle: kinds.contains(.randomIdle), posture: posture)
    }

    func builtIn(_ base: PetCharacter, kinds: Set<PetAlertKind>) -> PetCharacter {
        kinds.contains(.dailyPet) ? daily(on: today) : base
    }

    func supportsRest(for base: PetCharacter, kinds: Set<PetAlertKind>) -> Bool {
        if kinds.contains(.customPet), let custom { return custom.supportsRest }
        return PetPose.supportsRest(for: builtIn(base, kinds: kinds))
    }

    func displayName(for base: PetCharacter, kinds: Set<PetAlertKind>) -> String {
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if kinds.contains(.nickname), !trimmed.isEmpty { return String(trimmed.prefix(20)) }
        if let custom, kinds.contains(.customPet) { return custom.record.title }
        return builtIn(base, kinds: kinds).title
    }

    /// Shuffle once, then follow local calendar days. A stable set of at least
    /// two favourites always produces a different character the next morning.
    func daily(on date: Date) -> PetCharacter {
        let choices = favorites.isEmpty ? order : order.filter(favorites.contains)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let day = calendar.ordinality(of: .day, in: .era, for: date) ?? 0
        return choices[day % choices.count]
    }

    func setPlace(_ value: PetWeatherPlace?) {
        guard place != value else { return }
        place = value
        defaults.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: "desktopPet.weatherPlace")
        updateWeather()
    }

    func updateWeather() {
        weatherTask?.cancel()
        weatherTask = nil
        weatherIssue = nil
        checkedAt = nil
        sky = .none
        guard !active.isDisjoint(with: Self.weatherKinds), let place else { return }
        weatherTask = Task { [weak self, forecast] in
            while !Task.isCancelled {
                do {
                    let result = try await forecast(place)
                    guard !Task.isCancelled, let self, self.place == place else { return }
                    checkedAt = Date()
                    weatherIssue = nil
                    sky = result
                } catch {
                    guard !Task.isCancelled, let self, self.place == place else { return }
                    weatherIssue = "天气暂不可用，稍后会自动重试。"
                    sky = .none
                }
                do { try await Task.sleep(for: .seconds(1800)) } catch { return }
            }
        }
    }

    func add(_ url: URL) async throws {
        let result = try await Task.detached(priority: .userInitiated) { [library] in try library.add(url) }.value
        records.append(result.record)
        saveRecords()
        select(result.record.id, loaded: result)
    }

    func select(_ id: UUID?, loaded: PetCustomImage? = nil) {
        loadTask?.cancel()
        loadTask = nil
        selected = id
        defaults.set(id?.uuidString, forKey: "desktopPet.customSelection")
        custom = loaded
        customIssue = nil
        loadSelection()
    }

    func loadSelection() {
        guard let record = records.first(where: { $0.id == selected }), custom?.record != record,
              loadTask == nil else { return }
        loadTask = Task { [weak self, library] in
            let result = await Task.detached(priority: .utility) { try? library.load(record) }.value
            guard !Task.isCancelled, let self, selected == record.id else { return }
            loadTask = nil
            custom = result
            customIssue = result == nil ? "角色文件无法读取，已暂时显示内置角色。可移除后重新导入。" : nil
        }
    }

    func remove(_ record: PetCustomRecord) throws {
        guard records.contains(record) else { return }
        try library.remove(record)
        records.removeAll { $0.id == record.id }
        saveRecords()
        if selected == record.id { select(records.first?.id) }
    }

    private func saveRecords() {
        defaults.set(try? JSONEncoder().encode(records), forKey: "desktopPet.customRecords")
    }
}

@MainActor
final class PetStyleMonitor: PetAlertMonitor {
    private let kind: PetAlertKind
    private let style: PetStyleStore
    private var running = false

    init(kind: PetAlertKind, sink: PetAlertSink) {
        self.kind = kind
        style = sink.style
    }

    func start() {
        guard !running else { return }
        running = true
        style.start(kind)
    }

    func stop() {
        guard running else { return }
        running = false
        style.stop(kind)
    }

    isolated deinit { stop() }
}
