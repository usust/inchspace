import Foundation

/// Exact, local-only arithmetic for estimating transfer time. The calculator
/// never measures a connection, reads a file, or starts a transfer.
nonisolated enum TransferEstimateCalculator {
    static let inputByteLimit = 256
    static let fractionalDigitLimit = 6
    static let sizeByteLimit: UInt128 = UInt128(Int64.max)
    static let speedBitLimit: UInt128 = 1_000_000_000_000_000
    static let hourLimit: UInt128 = 999_999

    enum Mode: String, CaseIterable, Sendable {
        case duration = "估算用时"
        case rate = "所需速率"
    }

    enum SizeUnit: String, CaseIterable, Sendable {
        case b = "B", kb = "KB", mb = "MB", gb = "GB", tb = "TB"
        case kib = "KiB", mib = "MiB", gib = "GiB", tib = "TiB"

        fileprivate var factor: UInt128 {
            switch self {
            case .b: 1
            case .kb: 1_000
            case .mb: 1_000_000
            case .gb: 1_000_000_000
            case .tb: 1_000_000_000_000
            case .kib: 1_024
            case .mib: 1_048_576
            case .gib: 1_073_741_824
            case .tib: 1_099_511_627_776
            }
        }
    }

    enum SpeedUnit: String, CaseIterable, Sendable {
        case mbps = "Mbps", gbps = "Gbps", megabytesPerSecond = "MB/s", mebibytesPerSecond = "MiB/s"

        /// Number of bits per second represented by one unit.
        fileprivate var factor: UInt128 {
            switch self {
            case .mbps: 1_000_000
            case .gbps: 1_000_000_000
            case .megabytesPerSecond: 8_000_000
            case .mebibytesPerSecond: 8_388_608
            }
        }
    }

    enum Field: String, Sendable {
        case size = "大小", speed = "有效速率", hours = "小时", minutes = "分钟", seconds = "秒"
    }

    enum Failure: LocalizedError, Equatable, Sendable {
        case invalid(Field)
        case nonPositive(Field)
        case tooManyDecimals(Field)
        case notWholeBytes
        case outOfRange(Field)
        case invalidMinute
        case invalidSecond
        case zeroDuration

        var errorDescription: String? {
            switch self {
            case .invalid(let field):
                if field == .size || field == .speed {
                    "“\(field.rawValue)”请输入半角十进制数，例如 1 或 1.5。请勿包含空格、符号或指数。"
                } else { "“\(field.rawValue)”请输入半角整数，留空按 0 计。" }
            case .nonPositive(let field): "“\(field.rawValue)”必须大于 0。"
            case .tooManyDecimals(let field): "“\(field.rawValue)”最多保留 6 位小数。"
            case .notWholeBytes: "大小换算后有不足 1 字节的部分，请调整数值或单位。"
            case .outOfRange(.size): "数据大小不能超过 \(sizeByteLimit) 字节。"
            case .outOfRange(.speed): "有效速率不能超过 1,000,000 Gbps（1 Pbit/s）。"
            case .outOfRange(.hours): "小时不能超过 \(hourLimit)。"
            case .outOfRange(.minutes), .invalidMinute: "分钟必须是 0 至 59 的半角整数。"
            case .outOfRange(.seconds), .invalidSecond: "秒必须是 0 至 59 的半角整数。"
            case .zeroDuration: "总时长必须大于 0 秒。"
            }
        }
    }

    struct Result: Equatable, Sendable {
        let mode: Mode
        /// Exact byte count. The calculator limits this to Int64.max.
        let bytes: UInt128
        /// Rounded up in duration mode, or the requested total in rate mode.
        let durationSeconds: UInt128
        /// Set only for rate mode. This is the minimum integral bit/s.
        let requiredBitsPerSecond: UInt128?
        /// Set only for rate mode. The selected target unit is rounded up to
        /// 0.001 unit and retained as an exact integer number of milli-units.
        let targetUnit: SpeedUnit?
        let targetRateMilliUnits: UInt128?
        fileprivate let input: String

        var durationText: String {
            let hours = durationSeconds / 3_600
            let minutes = (durationSeconds % 3_600) / 60
            let remainder = durationSeconds % 60
            return "\(hours) 小时 \(minutes) 分 \(remainder) 秒"
        }

        var requiredBitsText: String? {
            requiredBitsPerSecond.map { "\($0) bit/s" }
        }

        var targetRateText: String? {
            guard let targetRateMilliUnits, let targetUnit else { return nil }
            let whole = targetRateMilliUnits / 1_000
            let fraction = targetRateMilliUnits % 1_000
            let digits = String(fraction)
            return "\(whole).\(String(repeating: "0", count: 3 - digits.count))\(digits) \(targetUnit.rawValue)"
        }

        var summary: String {
            var lines = [input]
            if let targetRateText, let requiredBitsText {
                lines.append("目标时长 \(durationText)（\(durationSeconds) 秒）")
                lines.append("所需速率 \(targetRateText)（向上取整至三位小数）")
                lines.append("整 bit/s 下限 \(requiredBitsText)")
            } else {
                lines.append("估算用时 \(durationText)（向上取整至 \(durationSeconds) 秒）")
            }
            lines.append("按恒定有效速率估算，实际用时会受网络和设备影响。")
            return lines.joined(separator: "\n")
        }
    }

    private struct DecimalValue {
        let coefficient: UInt128
        let scale: UInt128

        static func parse(_ text: String, field: Field) throws -> Self {
            guard text.utf8.count <= inputByteLimit else { throw Failure.outOfRange(field) }
            let parts = text.utf8.split(separator: 46, maxSplits: 1, omittingEmptySubsequences: false)
            guard !text.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { (48...57).contains($0) } }) else {
                throw Failure.invalid(field)
            }
            let fractional = parts.count == 2 ? parts[1].count : 0
            guard fractional <= fractionalDigitLimit else { throw Failure.tooManyDecimals(field) }
            guard let coefficient = UInt128(String(decoding: parts.joined(), as: UTF8.self)) else { throw Failure.outOfRange(field) }
            guard coefficient > 0 else { throw Failure.nonPositive(field) }
            var scale: UInt128 = 1
            for _ in 0..<fractional { scale *= 10 }
            return Self(coefficient: coefficient, scale: scale)
        }
    }

    /// Calculate either a duration from an effective speed, or the effective
    /// speed required to fit a positive target duration. Unused mode fields are
    /// deliberately ignored so a stale draft from the other mode cannot fail a
    /// calculation.
    static func calculate(mode: Mode, size: String, sizeUnit: SizeUnit, speed: String,
                          speedUnit: SpeedUnit, hours: String = "", minutes: String = "",
                          seconds: String = "", targetUnit: SpeedUnit = .mbps) throws -> Result {
        let bytes = try parseBytes(size, unit: sizeUnit)
        // bytes ≤ Int64.max. Multiplying bits by 10^6 still fits UInt128.
        let bits = bytes * 8
        let amount = "数据大小 \(size) \(sizeUnit.rawValue)（\(bytes) 字节）"
        switch mode {
        case .duration:
            let value = try DecimalValue.parse(speed, field: .speed)
            let speedNumerator = try multiply(value.coefficient, speedUnit.factor, field: .speed)
            guard speedNumerator <= speedBitLimit * value.scale else { throw Failure.outOfRange(.speed) }
            let duration = ceilDivide(bits * value.scale, speedNumerator)
            return Result(mode: mode, bytes: bytes, durationSeconds: duration, requiredBitsPerSecond: nil,
                          targetUnit: nil, targetRateMilliUnits: nil,
                          input: amount + "\n有效速率 \(speed) \(speedUnit.rawValue)")
        case .rate:
            let total = try parseDuration(hours: hours, minutes: minutes, seconds: seconds)
            guard total > 0 else { throw Failure.zeroDuration }
            // Compute each ceiling from the same exact fraction. For example,
            // 1 MiB in 1,000 s requires 0.001 MiB/s but 8,389 whole bit/s.
            let required = ceilDivide(bits, total)
            let milliUnits = ceilDivide(bits * 1_000, total * targetUnit.factor)
            return Result(mode: mode, bytes: bytes, durationSeconds: total, requiredBitsPerSecond: required,
                          targetUnit: targetUnit, targetRateMilliUnits: milliUnits, input: amount)
        }
    }

    private static func parseBytes(_ text: String, unit: SizeUnit) throws -> UInt128 {
        let value = try DecimalValue.parse(text, field: .size)
        let numerator = try multiply(value.coefficient, unit.factor, field: .size)
        guard numerator % value.scale == 0 else { throw Failure.notWholeBytes }
        let bytes = numerator / value.scale
        guard bytes > 0, bytes <= sizeByteLimit else { throw Failure.outOfRange(.size) }
        return bytes
    }

    private static func parseDuration(hours: String, minutes: String, seconds: String) throws -> UInt128 {
        let hourValue = try parseInteger(hours, field: .hours)
        guard hourValue <= hourLimit else { throw Failure.outOfRange(.hours) }
        let minuteValue = try parseInteger(minutes, field: .minutes)
        guard minuteValue <= 59 else { throw Failure.invalidMinute }
        let secondValue = try parseInteger(seconds, field: .seconds)
        guard secondValue <= 59 else { throw Failure.invalidSecond }
        return hourValue * 3_600 + minuteValue * 60 + secondValue
    }

    private static func parseInteger(_ text: String, field: Field) throws -> UInt128 {
        guard text.utf8.count <= inputByteLimit else { throw Failure.outOfRange(field) }
        if text.isEmpty { return 0 }
        guard text.utf8.allSatisfy({ (48...57).contains($0) }) else { throw Failure.invalid(field) }
        guard let value = UInt128(text) else { throw Failure.outOfRange(field) }
        return value
    }

    private static func multiply(_ lhs: UInt128, _ rhs: UInt128, field: Field) throws -> UInt128 {
        let (value, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        guard !overflow else { throw Failure.outOfRange(field) }
        return value
    }

    private static func ceilDivide(_ numerator: UInt128, _ denominator: UInt128) -> UInt128 {
        let quotient = numerator / denominator
        return numerator % denominator == 0 ? quotient : quotient + 1
    }
}
