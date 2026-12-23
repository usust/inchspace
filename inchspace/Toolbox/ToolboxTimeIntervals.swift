import Foundation

nonisolated enum ToolboxTimeIntervals {
    enum Format: String, CaseIterable, Sendable {
        case seconds = "Unix 秒", milliseconds = "Unix 毫秒", iso8601 = "ISO 8601"
    }

    struct Row: Identifiable, Sendable {
        let id: Int
        let utc: String
        let previous: Int64?
        let fromFirst: Int64
        let firstOccurrence: Int?
    }

    struct Report: Identifiable, Sendable {
        let id: UUID
        let rows: [Row]
        let ignoredLines: Int
    }

    static let byteLimit = 256 << 10
    static let lineLimit = 2_000

    enum Failure: LocalizedError {
        case tooLarge, tooManyLines(Int), tooFewTimes, invalid(Int, Format)

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "输入超过 256 KiB，请拆分后核对。"
            case .tooManyLines(let line): return "第 \(line) 行超过 \(lineLimit) 行上限（含空行），请拆分后核对。"
            case .tooFewTimes: return "请至少输入两个时间点，每行一个。空行和只有空格或 Tab 的行会忽略。"
            case let .invalid(line, format):
                let hint = switch format {
                case .seconds: "请用 Unix 秒，小数最多 3 位。"
                case .milliseconds: "请用整数 Unix 毫秒。"
                case .iso8601: "请用 ISO 8601 日期和时间，带 Z 或时区偏移（不超过 ±14:00），小数秒最多 3 位。"
                }
                return "第 \(line) 行的时间无效。\(hint)支持公元 1 至 9999 年。"
            }
        }
    }

    @concurrent static func analyze(_ input: String, format: Format) async throws -> Report {
        try Task.checkCancellation()
        guard input.utf8.count <= byteLimit else { throw Failure.tooLarge }
        let bytes = Array(input.utf8)
        let batch = ToolboxTimestamp.Batch()
        var start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        var line = 0
        var rows: [Row] = []
        var seen: [Int64: Int] = [:]
        var first: Int64 = 0, previous: Int64?
        while start < bytes.count {
            try Task.checkCancellation()
            line += 1
            guard line <= lineLimit else { throw Failure.tooManyLines(line) }
            var end = start
            while end < bytes.count, bytes[end] != 10, bytes[end] != 13 {
                if end.isMultiple(of: 4_096) { try Task.checkCancellation() }
                end += 1
            }
            let raw = bytes[start..<end]
            start = end
            if start < bytes.count {
                start += 1
                if bytes[end] == 13, start < bytes.count, bytes[start] == 10 { start += 1 }
            }
            if raw.allSatisfy({ $0 == 32 || $0 == 9 }) { continue }

            // The single-value parser trims Unicode whitespace. Here only space
            // and tab may pad a time, so other line separators must not disappear.
            guard raw.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { throw Failure.invalid(line, format) }
            let text = String(decoding: raw, as: UTF8.self)
            let time: ToolboxTimestamp
            do {
                switch format {
                case .seconds, .milliseconds: time = try ToolboxTimestamp(text, milliseconds: format == .milliseconds)
                case .iso8601: time = try batch.parseISO8601(text)
                }
            } catch { throw Failure.invalid(line, format) }

            let value = time.epochMilliseconds
            if rows.isEmpty { first = value }
            // The entire 0001...9999 span fits in Int64 milliseconds. A floating
            // point Date subtraction would lose precision even for adjacent values.
            let occurrence = seen[value]
            if occurrence == nil { seen[value] = line }
            rows.append(Row(id: line, utc: batch.utc(time), previous: previous.map { value - $0 },
                            fromFirst: value - first, firstOccurrence: occurrence))
            previous = value
        }
        try Task.checkCancellation()
        guard rows.count >= 2 else { throw Failure.tooFewTimes }
        return Report(id: UUID(), rows: rows, ignoredLines: line - rows.count)
    }
}
