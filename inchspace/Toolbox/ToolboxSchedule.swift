import AppKit
import Observation

/// This sheet owns its inputs. It never edits the timestamp converter's drafts.
@MainActor @Observable final class ToolboxSchedule {
    struct Zone: Identifiable {
        let zone: TimeZone
        let id: String
        let name: String

        init(_ zone: TimeZone) {
            // The Unicode time zone key groups IANA aliases (e.g. Katmandu/Kathmandu),
            // while regions that merely have the same offset remain separate choices.
            let key = Locale(identifier: "und@timezone=\(zone.identifier)").identifier(.bcp47)
            let utc = key == "und-u-tz-utc" || key == "und-u-tz-gmt"
            self.zone = utc ? .gmt : zone
            id = utc ? "UTC" : (key.hasPrefix("und-u-tz-") ? key : zone.identifier)
            name = utc ? "UTC" : zone.identifier
        }

        static let utc = Zone(.gmt)
    }

    struct Place: Identifiable {
        let zone: Zone
        let city: String
        var id: String { zone.id }

        private static let catalog: [Place] = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.dateFormat = "VVV" // CLDR exemplar city, e.g. 洛杉矶.
            // Foundation's list still spells some IANA names using the older alias.
            let modern = ["Asia/Kathmandu", "Asia/Kolkata", "Europe/Kyiv", "America/Nuuk"]
            let names = modern + TimeZone.knownTimeZoneIdentifiers.filter { !modern.contains($0) }
            return names.compactMap { name -> Place? in
                guard let timeZone = TimeZone(identifier: name) else { return nil }
                let zone = Zone(timeZone)
                formatter.timeZone = timeZone
                let city = zone.id == Zone.utc.id ? "协调世界时" : formatter.string(from: .now)
                return Place(zone: zone, city: city)
            }
        }()

        static func matching(_ query: String) -> [Place] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "_")
            var seen = Set<String>()
            return catalog.filter {
                (term.isEmpty || $0.zone.name.localizedCaseInsensitiveContains(term) || $0.city.contains(term))
                    && seen.insert($0.id).inserted
            }.sorted { $0.zone.name < $1.zone.name }
        }
    }

    struct Occurrence: Identifiable {
        let id: Date
        let offset: String
    }

    struct Window: Identifiable {
        let zone: Zone
        let start: String
        let end: String
        let changesDay: Bool
        let changesYear: Bool
        let changesOffset: Bool
        var id: String { zone.id }

        init(zone: Zone, instant: Date, minutes: Int) {
            self.zone = zone
            let finish = instant.addingTimeInterval(Double(minutes * 60))
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone.zone
            let from = Clock(instant, calendar: calendar)
            let to = Clock(finish, calendar: calendar)
            start = from.label
            end = to.label
            changesDay = from.day != to.day
            changesYear = from.day.prefix(4) != to.day.prefix(4)
            changesOffset = from.offset != to.offset
        }
    }

    struct Feedback: Identifiable {
        let id = UUID()
        let success: Bool
    }

    static let maximumTargets = 5
    let local: Zone
    private(set) var source: Zone
    private(set) var targets: [Zone]
    var day: String { didSet { if oldValue != day { changed() } } }
    var time: String { didSet { if oldValue != time { changed() } } }
    var duration = "60" { didSet { if oldValue != duration { changed() } } }
    private(set) var occurrences: [Occurrence] = []
    private(set) var selected: Date?
    private(set) var windows: [Window] = []
    private(set) var issue: String?
    private(set) var feedback: Feedback?
    private(set) var revision = UUID()
    private var closed = false

    init(now: Date = .now, local: TimeZone = .current) {
        let zone = Zone(local)
        self.local = zone
        source = zone
        targets = zone.id == Zone.utc.id ? [] : [.utc]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone.zone
        let clock = Clock(now, calendar: calendar)
        day = clock.day
        time = clock.time
        resolve()
    }

    func setSource(_ zone: Zone, revision: UUID) {
        guard !closed, revision == self.revision, source.id != zone.id else { return }
        if let index = targets.firstIndex(where: { $0.id == zone.id }) { targets[index] = source }
        source = zone
        changed()
    }

    func add(_ zone: Zone, revision: UUID) {
        guard !closed, revision == self.revision, targets.count < Self.maximumTargets,
              zone.id != source.id, !targets.contains(where: { $0.id == zone.id }) else { return }
        targets.append(zone)
        changed(keepOccurrence: true)
    }

    func remove(_ zone: Zone, revision: UUID) {
        guard !closed, revision == self.revision, let index = targets.firstIndex(where: { $0.id == zone.id }) else { return }
        targets.remove(at: index)
        changed(keepOccurrence: true)
    }

    func choose(_ occurrence: Occurrence, revision: UUID) {
        guard !closed, revision == self.revision, occurrences.contains(where: { $0.id == occurrence.id }) else { return }
        selected = occurrence.id
        changed(keepOccurrence: true)
    }

    var notice: String? {
        guard !closed, issue == nil, windows.count > 1 else { return nil }
        let rows = windows.enumerated().map { index, window in
            "\(index == 0 ? "来源" : "目标") · \(window.zone.name)\n\(window.start) → \(window.end)"
        }
        return (["跨时区排期（实际时长 \(duration) 分钟）"] + rows).joined(separator: "\n\n")
    }

    func copy(revision: UUID, to board: NSPasteboard) {
        guard revision == self.revision, let notice else { return }
        board.clearContents()
        feedback = Feedback(success: board.setString(notice, forType: .string))
    }

    func clearFeedback(_ id: UUID) {
        if feedback?.id == id { feedback = nil }
    }

    func beginZoneSelection() {
        feedback = nil
        revision = UUID()
    }

    func close() {
        closed = true
        revision = UUID()
        feedback = nil
    }

    private func changed(keepOccurrence: Bool = false) {
        revision = UUID()
        feedback = nil
        if !keepOccurrence { selected = nil }
        resolve()
    }

    private func resolve() {
        windows = []
        occurrences = []
        let wall: Date
        do { wall = try Clock.wallTime(day: day, time: time) }
        catch { issue = error.rawValue; return }
        guard duration.wholeMatch(of: #/[1-9][0-9]{0,3}/#) != nil, let minutes = Int(duration), minutes <= 1_440 else {
            issue = "时长须为 1–1440 之间的整数分钟。"
            return
        }
        let matches = Clock.occurrences(of: wall, in: source.zone)
        guard let first = matches.first else {
            issue = "来源时区跳过了这个当地时间，请更换日期或时间。"
            return
        }
        if matches.count > 1 { occurrences = matches }
        guard let instant = matches.count == 1 ? first.id : matches.first(where: { $0.id == selected })?.id else {
            issue = "来源时间出现两次，请选择其中一次。"
            return
        }
        guard !targets.isEmpty else { issue = "请至少添加一个目标时区。"; return }
        issue = nil
        windows = ([source] + targets).map { Window(zone: $0, instant: instant, minutes: minutes) }
    }

    struct Clock {
        enum Issue: String, Error {
            case day = "请输入 2000–2099 年的日期，格式为 YYYY-MM-DD。"
            case time = "请按 24 小时制输入时间，例如 09:30。"
            case calendar = "日期无效，请核对月份和日数。"
        }

        /// A UTC representation of the typed components, before applying a zone.
        static func wallTime(day: String, time: String) throws(Issue) -> Date {
            guard let date = day.wholeMatch(of: #/(20[0-9]{2})-([0-9]{2})-([0-9]{2})/#),
                  let year = Int(date.1), let month = Int(date.2), let number = Int(date.3) else { throw .day }
            guard let clock = time.wholeMatch(of: #/([0-9]{2}):([0-9]{2})/#),
                  let hour = Int(clock.1), hour < 24, let minute = Int(clock.2), minute < 60 else { throw .time }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let parts = DateComponents(year: year, month: month, day: number, hour: hour, minute: minute)
            guard parts.isValidDate(in: calendar), let wall = calendar.date(from: parts) else { throw .calendar }
            return wall
        }

        // In 2000–2099 IANA offsets are whole minutes within ±14 hours. Inverting
        // each possible offset avoids normalising skipped dates, and also catches
        // half-hour folds that Calendar's repeatedTimePolicy can miss on macOS.
        static func occurrences(of wall: Date, in zone: TimeZone) -> [Occurrence] {
            stride(from: 14 * 3600, through: -14 * 3600, by: -60).compactMap { offset in
                let instant = wall.addingTimeInterval(-Double(offset))
                guard zone.secondsFromGMT(for: instant) == offset else { return nil }
                return Occurrence(id: instant, offset: offsetLabel(offset))
            }
        }

        let day: String
        let time: String
        let weekday: String
        let offset: Int
        var label: String { "\(day) \(weekday) \(time) \(Self.offsetLabel(offset))" }

        init(_ date: Date, calendar: Calendar) {
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: date)
            day = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
            time = String(format: "%02d:%02d", parts.hour!, parts.minute!)
            weekday = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"][parts.weekday! - 1]
            offset = calendar.timeZone.secondsFromGMT(for: date)
        }

        static func offsetLabel(_ offset: Int) -> String {
            let minutes = abs(offset) / 60
            return "UTC" + (offset < 0 ? "-" : "+") + String(format: "%02d:%02d", minutes / 60, minutes % 60)
        }
    }
}
