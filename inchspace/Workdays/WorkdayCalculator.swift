import Foundation

nonisolated enum WorkdayCalculator {
    static let byteLimit = 64 * 1024
    static let lineLimit = 2_000
    static let countLimit = 100_000

    enum Direction: String, CaseIterable, Sendable {
        case forward = "往后", backward = "往前"
    }

    enum Column: String, Sendable {
        case extraRest = "额外休息", extraWork = "额外上班"
    }

    enum Failure: LocalizedError, Equatable, Sendable {
        case invalidStart, invalidEnd, reversedRange, invalidWeekday
        case invalidBase, invalidCount, outOfRange
        case tooLarge(Column), tooManyLines(Column), invalidDate(Column, line: Int)
        case conflict(restLine: Int, workLine: Int)

        var errorDescription: String? {
            switch self {
            case .invalidStart: "开始日期无效，请按 YYYY-MM-DD 输入 1900–2199 年的公历日期。"
            case .invalidEnd: "结束日期无效，请按 YYYY-MM-DD 输入 1900–2199 年的公历日期。"
            case .reversedRange: "开始日期晚于结束日期，请交换起止日期。"
            case .invalidWeekday: "每周休息日只能选择周一至周日。"
            case .invalidBase: "基准日期无效，请按 YYYY-MM-DD 输入 1900–2199 年的公历日期。"
            case .invalidCount: "工作日数无效，请用半角数字输入 1 至 100000 的正整数。"
            case .outOfRange: "按当前方向和规则，在 1900–2199 年内找不到足够的工作日。请调整基准日期、工作日数或休息安排。"
            case .tooLarge(let column): "“\(column.rawValue)”超过 64 KiB，请缩短后重试。"
            case .tooManyLines(let column): "“\(column.rawValue)”超过 \(lineLimit) 行（含空行），请减少行数后重试。"
            case .invalidDate(let column, let line):
                "“\(column.rawValue)”第 \(line) 行日期无效，请按 YYYY-MM-DD 输入 1900–2199 年的公历日期，每行一个。"
            case .conflict(let restLine, let workLine):
                "“额外休息”第 \(restLine) 行和“额外上班”第 \(workLine) 行为同一天，请只在一栏保留该日期。"
            }
        }
    }

    struct Result: Equatable, Sendable {
        let totalDays, workdays, restDays: Int
        let addedWorkdays, addedRestDays: Int
        let unchangedCount, outsideCount, duplicateCount: Int
    }

    struct Projection: Equatable, Sendable {
        let target: String
        let weekday: Int
        /// Calendar distance from the base, even when the base counts as day one.
        let elapsedDays: Int
        let summary: Result
    }

    static func isReversed(start: String, end: String) -> Bool {
        guard let first = dayNumber(start), let last = dayNumber(end) else { return false }
        return first > last
    }

    @concurrent static func calculate(start: String, end: String, includeStart: Bool, includeEnd: Bool,
                                      restWeekdays: Set<Int>, extraRest: String, extraWork: String) async throws -> Result {
        try Task.checkCancellation()
        guard let startDay = dayNumber(start) else { throw Failure.invalidStart }
        guard let endDay = dayNumber(end) else { throw Failure.invalidEnd }
        guard startDay <= endDay else { throw Failure.reversedRange }
        let rules = try Rules(restWeekdays: restWeekdays, extraRest: extraRest, extraWork: extraWork)
        return try rules.summary(first: startDay + (includeStart ? 0 : 1), last: endDay - (includeEnd ? 0 : 1))
    }

    @concurrent static func project(base: String, direction: Direction, count: String, includeBase: Bool,
                                    restWeekdays: Set<Int>, extraRest: String, extraWork: String) async throws -> Projection {
        try Task.checkCancellation()
        guard let baseDay = dayNumber(base) else { throw Failure.invalidBase }
        guard count.utf8.count <= 256, count.utf8.allSatisfy({ (48...57).contains($0) }),
              var remaining = Int(count), (1...countLimit).contains(remaining) else { throw Failure.invalidCount }
        let rules = try Rules(restWeekdays: restWeekdays, extraRest: extraRest, extraWork: extraWork)
        let step = direction == .forward ? 1 : -1
        let first = includeBase ? baseDay : baseDay + step
        guard let limit = dayNumber(direction == .forward ? "2199-12-31" : "1900-01-01") else { throw Failure.outOfRange }
        // At most 109,573 integer days, even when every weekday is a rest day.
        for day in stride(from: first, through: limit, by: step) {
            if day % 256 == 0 { try Task.checkCancellation() }
            guard rules.isWorkday(day) else { continue }
            remaining -= 1
            if remaining > 0 { continue }
            let date = Date(timeIntervalSinceReferenceDate: Double(day * 86_400))
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            guard let year = parts.year, let month = parts.month, let dateDay = parts.day else { throw Failure.outOfRange }
            let target = String(format: "%04d-%02d-%02d", year, month, dateDay)
            return Projection(target: target, weekday: weekday(day), elapsedDays: abs(day - baseDay),
                              summary: try rules.summary(first: min(first, day), last: max(first, day)))
        }
        try Task.checkCancellation()
        throw Failure.outOfRange
    }

    private static func weekday(_ day: Int) -> Int {
        // The reference date was a Monday. Normalize negative remainders before 2001.
        (day % 7 + 7) % 7 + 1
    }

    private struct Rules {
        let restWeekdays: Set<Int>
        private var dates = [Int: (column: Column, line: Int)]()
        private var duplicates = 0

        init(restWeekdays: Set<Int>, extraRest: String, extraWork: String) throws {
            guard restWeekdays.allSatisfy((1...7).contains) else { throw Failure.invalidWeekday }
            self.restWeekdays = restWeekdays
            // Check both complete lists even when a conflict falls outside the result.
            for (column, text) in [(Column.extraRest, extraRest), (.extraWork, extraWork)] {
                try read(text, column: column) { day, line in
                    if let previous = dates[day] {
                        guard previous.column == column else {
                            throw Failure.conflict(restLine: previous.line, workLine: line)
                        }
                        duplicates += 1
                    } else {
                        dates[day] = (column, line)
                    }
                }
            }
        }

        private func isRest(_ day: Int) -> Bool { restWeekdays.contains(weekday(day)) }

        func isWorkday(_ day: Int) -> Bool {
            if let override = dates[day] { return override.column == .extraWork }
            return !isRest(day)
        }

        func summary(first: Int, last: Int) throws -> Result {
            let total = max(0, last - first + 1)
            var restDays = total / 7 * restWeekdays.count
            for offset in 0..<(total % 7) where isRest(first + offset) { restDays += 1 }
            var addedWork = 0, addedRest = 0, unchanged = 0, outside = 0
            for (day, entry) in dates {
                if day < first || day > last { outside += 1 }
                else if isRest(day) == (entry.column == .extraRest) { unchanged += 1 }
                else if entry.column == .extraRest { addedRest += 1 }
                else { addedWork += 1 }
            }
            try Task.checkCancellation()
            restDays += addedRest - addedWork
            return Result(totalDays: total, workdays: total - restDays, restDays: restDays,
                          addedWorkdays: addedWork, addedRestDays: addedRest, unchangedCount: unchanged,
                          outsideCount: outside, duplicateCount: duplicates)
        }
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    // Use UTC midnight as an integer day index, independent of local time changes.
    private static func dayNumber(_ text: String) -> Int? {
        guard text.utf8.count == 10, let date = text.wholeMatch(of: #/([0-9]{4})-([0-9]{2})-([0-9]{2})/#),
              let year = Int(date.1), (1900...2199).contains(year),
              let month = Int(date.2), let day = Int(date.3) else { return nil }
        let parts = DateComponents(year: year, month: month, day: day)
        guard parts.isValidDate(in: calendar), let midnight = calendar.date(from: parts) else { return nil }
        return Int(midnight.timeIntervalSinceReferenceDate) / 86_400
    }

    private static func read(_ text: String, column: Column, visit: (Int, Int) throws -> Void) throws {
        guard text.utf8.count <= byteLimit else { throw Failure.tooLarge(column) }
        let bytes = Array(text.utf8)
        var start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0, line = 0
        while start < bytes.count {
            try Task.checkCancellation()
            line += 1
            guard line <= lineLimit else { throw Failure.tooManyLines(column) }
            var end = start
            while end < bytes.count, bytes[end] != 10, bytes[end] != 13 { end += 1 }
            var left = start, right = end
            while left < right, bytes[left] == 32 || bytes[left] == 9 { left += 1 }
            while left < right, bytes[right - 1] == 32 || bytes[right - 1] == 9 { right -= 1 }
            if left < right {
                guard right - left == 10, let day = dayNumber(String(decoding: bytes[left..<right], as: UTF8.self)) else {
                    throw Failure.invalidDate(column, line: line)
                }
                try visit(day, line)
            }
            guard end < bytes.count else { break }
            start = end + 1
            if bytes[end] == 13, start < bytes.count, bytes[start] == 10 { start += 1 }
        }
    }
}
