import Foundation

/// A whole number of milliseconds keeps unit changes exact, including before 1970.
nonisolated struct ToolboxTimestamp {
    private static let range: Range<Int64> = -62_135_596_800_000..<253_402_300_800_000
    private let value: Int64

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
