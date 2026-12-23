import Foundation

/// A local, five-field numeric Cron preview. No scheduler or command is involved.
nonisolated enum ToolboxCronEngine {
    enum Field: String, Sendable {
        case minute = "分", hour = "时", day = "日", month = "月", weekday = "星期"

        var range: ClosedRange<Int> {
            switch self {
            case .minute: 0...59
            case .hour: 0...23
            case .day: 1...31
            case .month: 1...12
            case .weekday: 0...7
            }
        }
    }

    enum Failure: LocalizedError, Equatable, Sendable {
        case tooLong, format, field(Field), baseline, timeZone

        var errorDescription: String? {
            switch self {
            case .tooLong: "Cron 表达式不能超过 256 字节。"
            case .format: "请依次输入分钟、小时、日、月和星期，使用半角字符，用空格或制表符分隔五段。"
            case .field(let field):
                "请检查“\(field.rawValue)”字段。范围为 \(field.range.lowerBound)–\(field.range.upperBound)，支持 *、*/步长、数字、升序范围和逗号列表，步长须为正整数。"
            case .baseline: "基准时间在所选时区须为 2000–2099 年。"
            case .timeZone: "请选择 UTC 偏移在 ±14 小时内且为整分钟的时区。"
            }
        }
    }

    private struct Rule {
        let minutes, hours, days, months, weekdays: Set<Int>
        let requireBothDays: Bool

        init(_ expression: String) throws {
            guard expression.utf8.count <= 256 else { throw Failure.tooLong }
            guard expression.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { throw Failure.format }
            let fields = expression.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 5 else { throw Failure.format }
            minutes = try Self.values(fields[0], .minute)
            hours = try Self.values(fields[1], .hour)
            days = try Self.values(fields[2], .day)
            months = try Self.values(fields[3], .month)
            weekdays = try Self.values(fields[4], .weekday)
            // Only a leading star (including */step) counts as unrestricted syntax.
            requireBothDays = fields[2].first == "*" || fields[4].first == "*"
        }

        private static func values(_ text: Substring, _ field: Field) throws -> Set<Int> {
            func number(_ source: Substring) throws -> Int {
                guard source.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(source) else {
                    throw Failure.field(field)
                }
                return value
            }
            var result = Set<Int>()
            let items = text.split(separator: ",", omittingEmptySubsequences: false)
            for item in items {
                let parts = item.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count <= 2 else { throw Failure.field(field) }
                let step = parts.count == 2 ? try number(parts[1]) : 1
                guard step > 0 else { throw Failure.field(field) }
                let range: ClosedRange<Int>
                if parts[0] == "*" {
                    guard items.count == 1 else { throw Failure.field(field) }
                    range = field.range
                } else {
                    let ends = parts[0].split(separator: "-", omittingEmptySubsequences: false)
                    guard ends.count == 2 || (ends.count == 1 && parts.count == 1) else { throw Failure.field(field) }
                    let lower = try number(ends[0])
                    let upper = ends.count == 2 ? try number(ends[1]) : lower
                    guard field.range.contains(lower), field.range.contains(upper), lower <= upper else {
                        throw Failure.field(field)
                    }
                    range = lower...upper
                }
                // A step larger than the range still includes its first value.
                for n in stride(from: range.lowerBound, through: range.upperBound, by: min(step, range.count)) {
                    result.insert(field == .weekday && n == 7 ? 0 : n)
                }
            }
            return result
        }

        func matches(_ date: DateComponents) -> Bool {
            guard let month = date.month, let day = date.day, let weekday = date.weekday,
                  months.contains(month) else { return false }
            let byDay = days.contains(day), byWeekday = weekdays.contains(weekday - 1)
            return requireBothDays ? byDay && byWeekday : byDay || byWeekday
        }
    }

    @concurrent static func preview(_ expression: String, after: Date, in zone: TimeZone) async throws -> [Date] {
        try Task.checkCancellation()
        let rule = try Rule(expression)
        let start = 946_684_800, end = 4_102_444_800 // 2000-01-01 and 2100-01-01 at 00:00 UTC
        let maximumOffset = 14 * 3_600
        func offset(_ date: Date) throws -> Int {
            let value = zone.secondsFromGMT(for: date)
            guard (-maximumOffset...maximumOffset).contains(value), value.isMultiple(of: 60) else { throw Failure.timeZone }
            return value
        }
        guard (Double(start - maximumOffset)..<Double(end + maximumOffset)).contains(after.timeIntervalSince1970) else {
            throw Failure.baseline
        }
        let second = Int(after.timeIntervalSinceReferenceDate.rounded(.down)) + Int(Date.timeIntervalBetween1970AndReferenceDate)
        guard try (start..<end).contains(second + offset(after)) else { throw Failure.baseline }
        let first = second / 60 + 1, limit = (end + maximumOffset) / 60
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func acceptsDay(_ day: Int) -> Bool {
            guard (start / 60..<end / 60).contains(day) else { return false }
            let date = Date(timeIntervalSince1970: Double(day * 60))
            return rule.matches(calendar.dateComponents([.month, .day, .weekday], from: date))
        }

        // Every UTC day overlaps at most three local calendar dates. Skip the
        // entire block when none qualify, including impossible dates like 31 Feb.
        // Scan absolute minutes in order so gaps vanish and folds stay interleaved.
        let perDay = 1_440, firstDay = first - first % perDay
        var previous = acceptsDay(firstDay - perDay), current = acceptsDay(firstDay)
        var results = [Date]()
        for day in stride(from: firstDay, to: limit, by: perDay) {
            try Task.checkCancellation()
            let days = [previous, current, acceptsDay(day + perDay)]
            previous = current
            current = days[2]
            guard days.contains(true) else { continue }
            for minute in max(first, day)..<min(day + perDay, limit) {
                if minute.isMultiple(of: 256) { try Task.checkCancellation() }
                let date = Date(timeIntervalSince1970: Double(minute * 60))
                let local = try perDay + minute - day + offset(date) / 60
                guard days[local / perDay], rule.hours.contains(local % perDay / 60),
                      rule.minutes.contains(local % 60) else { continue }
                results.append(date)
                if results.count == 10 {
                    try Task.checkCancellation()
                    return results
                }
            }
        }
        try Task.checkCancellation()
        return results
    }
}
