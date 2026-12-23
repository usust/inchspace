import Foundation

/// A whole number of milliseconds keeps unit changes exact, including before 1970.
nonisolated struct ToolboxTimestamp {
    private static let range: Range<Int64> = -62_135_596_800_000..<253_402_300_800_000
    private let value: Int64
    var epochMilliseconds: Int64 { value }

    init(date: Date) throws {
        let rounded = (date.timeIntervalSince1970 * 1_000).rounded()
        guard let value = Int64(exactly: rounded), Self.range.contains(value) else {
            throw DeveloperToolbox.ConversionError.invalidDate
        }
        self.value = value
    }

    init(_ text: String, milliseconds: Bool) throws {
        let invalid = DeveloperToolbox.ConversionError.invalidDate
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let negative = input.first == "-"
        let digits = input.dropFirst(negative || input.first == "+" ? 1 : 0)
        let parts = digits.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = parts.first, !whole.isEmpty, whole.utf8.allSatisfy({ (48...57).contains($0) }),
              let integer = Int64(whole), integer <= Self.range.upperBound else { throw invalid }
        var magnitude = integer
        if milliseconds {
            guard parts.count == 1 else { throw invalid }
        } else {
            magnitude *= 1_000
            if parts.count == 2 {
                let fraction = parts[1].utf8
                guard (1...3).contains(fraction.count), fraction.allSatisfy({ (48...57).contains($0) }),
                      let decimal = Int64(parts[1]) else { throw invalid }
                magnitude += decimal * (fraction.count == 1 ? 100 : fraction.count == 2 ? 10 : 1)
            }
        }
        value = negative ? -magnitude : magnitude
        guard Self.range.contains(value) else { throw invalid }
    }

    private struct ISOParser {
        let formatter = ToolboxTimestamp.formatter(in: .gmt)
        // xxxxx can include seconds in historical offsets, e.g. Shanghai +08:05:43.
        let pattern = #/([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]{1,3}))?(?:Z|([+-])([0-9]{2}):([0-9]{2})(?::([0-9]{2}))?)/#
    }

    init(iso8601 text: String) throws {
        try self.init(iso8601: text, parser: ISOParser())
    }

    private init(iso8601 text: String, parser: ISOParser) throws {
        let invalid = DeveloperToolbox.ConversionError.invalidISODate
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = input.wholeMatch(of: parser.pattern) else { throw invalid }
        let (_, dateText, fraction, sign, hours, minutes, seconds) = match.output
        guard let h = Int64(hours ?? "0"), let m = Int64(minutes ?? "0"), let s = Int64(seconds ?? "0"),
              m < 60, s < 60, h * 3_600 + m * 60 + s <= 14 * 3_600,
              let millis = Int64((String(fraction ?? "") + "000").prefix(3)) else { throw invalid }

        // Validate the wall time in UTC before subtracting the explicit offset. Keep
        // fractional seconds out of DateFormatter so excess precision is never rounded.
        guard let parsed = parser.formatter.date(from: String(dateText)), parser.formatter.string(from: parsed) == dateText,
              let whole = Int64(exactly: parsed.timeIntervalSince1970) else { throw invalid }
        let offset = (sign == "-" ? -1 : 1) * (h * 3_600 + m * 60 + s)
        value = (whole - offset) * 1_000 + millis
        guard Self.range.contains(value) else { throw invalid }
    }

    private static func formatter(in zone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .iso8601)
        // Use the same Gregorian rule on both sides of October 1582.
        formatter.gregorianStartDate = .distantPast
        formatter.timeZone = zone
        formatter.isLenient = false
        formatter.dateFormat = "uuuu-MM-dd'T'HH:mm:ss"
        return formatter
    }

    /// At the ends of the range a local offset can put the wall time in year 0 or 10000.
    func displayZone(_ zone: TimeZone) -> TimeZone {
        let offset = Int64(zone.secondsFromGMT(for: wholeSecond))
        guard abs(offset) <= 14 * 3_600, Self.range.contains(value + offset * 1_000) else { return .gmt }
        return zone
    }

    private static func isoFormatter(in zone: TimeZone) -> DateFormatter {
        let formatter = Self.formatter(in: zone)
        formatter.dateFormat += ".SSSxxxxx"
        return formatter
    }

    func isoDate(in zone: TimeZone) -> String {
        Self.isoFormatter(in: displayZone(zone)).string(from: date)
    }

    /// Each batch owns its formatters. Parsing wall times and displaying instants
    /// use different formats, both with the same proleptic Gregorian rules.
    struct Batch {
        private let parser = ISOParser()
        private let output = ToolboxTimestamp.isoFormatter(in: .gmt)

        func parseISO8601(_ text: String) throws -> ToolboxTimestamp {
            try ToolboxTimestamp(iso8601: text, parser: parser)
        }

        func utc(_ time: ToolboxTimestamp) -> String {
            output.string(from: time.date)
        }
    }

    var date: Date { Date(timeIntervalSince1970: Double(value) / 1_000) }
    private var remainder: Int64 { (value % 1_000 + 1_000) % 1_000 }
    var wholeSecond: Date { Date(timeIntervalSince1970: Double((value - remainder) / 1_000)) }
    var fraction: TimeInterval { Double(remainder) / 1_000 }

    func text(milliseconds: Bool) -> String {
        if milliseconds { return String(value) }
        let fraction = abs(value % 1_000)
        guard fraction != 0 else { return String(value / 1_000) }
        let sign = value < 0 ? "-" : ""
        return sign + String(abs(value / 1_000)) + "." + String(format: "%03d", Int(fraction))
    }
}
