import Foundation

nonisolated struct RadixFraction: Sendable {
    let decimal: String
    let binary: String
    let exact: Bool
    let floats: [RadixFloat]

    /// The ordinary numeric hexadecimal form of the visible binary result.
    ///
    /// This deliberately uses `binary`, rather than an IEEE bit pattern. That
    /// keeps the display aligned with the selected fraction precision. A
    /// truncated binary result is therefore converted as-is and remains an
    /// approximation according to `exact`.
    var hexadecimal: String {
        Self.hexadecimal(from: binary)
    }

    init(_ input: String, radix: Int, precision: Int) throws {
        guard [2, 10].contains(radix), (1...128).contains(precision) else { throw InputError.settings }
        guard input.utf8.count <= 4096 else { throw InputError.tooLong }
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        let negative = text.first == "-" || text.first == "−"
        if negative || text.first == "+" { text.removeFirst() }
        if radix == 2, text.hasPrefix("0b") || text.hasPrefix("0B") { text.removeFirst(2) }

        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, !parts.allSatisfy(\.isEmpty) else { throw InputError.invalid(radix) }
        var whole = try Self.digits(parts[0], radix: radix)
        var decimals = parts.count == 2 ? try Self.digits(parts[1], radix: radix) : []
        guard whole.count + decimals.count <= 1100 else { throw InputError.tooLong }
        whole = Array(whole.drop(while: { $0 == 0 }))
        while decimals.last == 0 { decimals.removeLast() }

        func format(_ whole: [UInt8], _ decimals: [UInt8]) -> String {
            var output = negative ? "-" : ""
            output += whole.isEmpty ? "0" : String(decoding: whole.map { $0 + 48 }, as: UTF8.self)
            if !decimals.isEmpty { output += "." + String(decoding: decimals.map { $0 + 48 }, as: UTF8.self) }
            return output
        }

        var resultWhole: [UInt8] = []
        var resultDecimals: [UInt8] = []
        let half: UInt64
        if radix == 10 {
            decimal = format(whole, decimals)
            // Keep the decimal remainder exact, even after producing the last visible bit.
            while !whole.isEmpty {
                resultWhole.append(Self.halve(&whole))
                if whole.first == 0 { whole.removeFirst() }
            }
            resultWhole.reverse()
            while !decimals.isEmpty, resultDecimals.count < max(precision, 25) {
                resultDecimals.append(Self.double(&decimals))
                if decimals.last == 0 { decimals.removeLast() }
            }
            binary = format(resultWhole, Array(resultDecimals.prefix(precision)))
            exact = decimals.isEmpty && resultDecimals.count <= precision
            half = Self.halfMagnitude(resultWhole, resultDecimals, remainder: !decimals.isEmpty)
        } else {
            binary = format(whole, decimals)
            half = Self.halfMagnitude(whole, decimals, remainder: false)
            for bit in whole {
                if Self.double(&resultWhole, carry: bit) == 1 { resultWhole.insert(1, at: 0) }
            }
            // Reading from the least significant bit gives (bit + remainder) / 2.
            for bit in decimals.reversed() {
                if Self.halve(&resultDecimals, carry: bit) == 1 { resultDecimals.append(5) }
            }
            decimal = format(resultWhole, resultDecimals)
            exact = true
        }

        // Parse the original exact value at each precision. A Double intermediate or the
        // truncated binary preview would introduce a second rounding step near a midpoint.
        guard let single = Float(decimal), let double = Double(decimal) else {
            throw InputError.invalid(radix)
        }
        floats = [RadixFloat(bits: half | (negative ? 0x8000 : 0), width: 16, original: decimal),
                  RadixFloat(bits: UInt64(single.bitPattern), width: 32, original: decimal),
                  RadixFloat(bits: double.bitPattern, width: 64, original: decimal)]
    }

    /// Binary16's least subnormal is 2^-24. Keep one extra bit and whether any
    /// later bit is set so rounding to nearest, ties to even also works on Intel.
    private static func halfMagnitude(_ whole: [UInt8], _ decimals: [UInt8], remainder: Bool) -> UInt64 {
        guard whole.count <= 16 else { return 0x7C00 }
        var scaled: UInt64 = 0
        for bit in whole + decimals.prefix(25) { scaled = scaled << 1 | UInt64(bit) }
        scaled <<= max(0, 25 - decimals.count)

        // Keep 11 significant bits. The implicit leading bit contributes 1 to the biased exponent.
        let shift = max(1, UInt64.bitWidth - scaled.leadingZeroBitCount - 11)
        let magnitude = (UInt64(shift - 1) << 10) + (scaled >> shift)
        let midpoint = UInt64(1) << (shift - 1)
        let discarded = scaled & (2 * midpoint - 1)
        let more = remainder || decimals.dropFirst(25).contains(1)
        let roundUp = discarded > midpoint || (discarded == midpoint && (more || magnitude & 1 == 1))
        return magnitude + (roundUp ? 1 : 0)
    }

    private static func digits(_ text: Substring, radix: Int) throws -> [UInt8] {
        var digits: [UInt8] = []
        var needsDigit = true
        for character in text {
            if !needsDigit, character == "_" || character == " " {
                needsDigit = true
                continue
            }
            guard character.isASCII, let digit = character.wholeNumberValue, digit < radix else {
                throw InputError.invalid(radix)
            }
            digits.append(UInt8(digit))
            needsDigit = false
        }
        if needsDigit && !text.isEmpty { throw InputError.invalid(radix) }
        return digits
    }

    private static func halve(_ digits: inout [UInt8], carry: UInt8 = 0) -> UInt8 {
        var remainder = carry
        for index in digits.indices {
            let value = remainder * 10 + digits[index]
            digits[index] = value / 2
            remainder = value % 2
        }
        return remainder
    }

    private static func double(_ digits: inout [UInt8], carry: UInt8 = 0) -> UInt8 {
        var overflow = carry
        for index in digits.indices.reversed() {
            let value = digits[index] * 2 + overflow
            digits[index] = value % 10
            overflow = value / 10
        }
        return overflow
    }

    private static func hexadecimal(from binary: String) -> String {
        var source = binary[...]
        let negative = source.first == "-"
        if negative { source.removeFirst() }

        let pieces = source.split(separator: ".", omittingEmptySubsequences: false)
        // `binary` is produced by this type, so it normally has one or two
        // pieces. Keep this fallback total if a future formatter changes.
        let whole = pieces.first.map(String.init) ?? "0"
        let fraction = pieces.count > 1 ? String(pieces[1]) : ""

        let wholePadding = (4 - whole.count % 4) % 4
        let paddedWhole = String(repeating: "0", count: wholePadding) + whole
        let wholeDigits = Self.hexDigits(paddedWhole)
        // Remove only redundant complete zero nibbles. A zero value still has
        // one visible integer digit, which keeps `0x0.A` unambiguous.
        let trimmedWhole = String(wholeDigits.drop(while: { $0 == "0" })).isEmpty
            ? "0"
            : String(wholeDigits.drop(while: { $0 == "0" }))

        var result = (negative ? "-" : "") + "0x" + trimmedWhole
        guard !fraction.isEmpty else { return result }
        let fractionPadding = (4 - fraction.count % 4) % 4
        let paddedFraction = fraction + String(repeating: "0", count: fractionPadding)
        result += "." + Self.hexDigits(paddedFraction)
        return result
    }

    private static func hexDigits(_ bits: String) -> String {
        var result = String()
        result.reserveCapacity(bits.count / 4)
        var index = bits.startIndex
        while index < bits.endIndex {
            let end = bits.index(index, offsetBy: 4, limitedBy: bits.endIndex) ?? bits.endIndex
            let nibble = bits[index..<end].reduce(0) { partial, bit in
                partial * 2 + (bit == "1" ? 1 : 0)
            }
            result.append("0123456789ABCDEF"[String.Index(utf16Offset: nibble, in: "0123456789ABCDEF")])
            index = end
        }
        return result.isEmpty ? "0" : result
    }

    private enum InputError: LocalizedError {
        case settings, invalid(Int), tooLong

        var errorDescription: String? {
            switch self {
            case .settings: "请选择二进制或十进制，并设置 1 到 128 位小数。"
            case .invalid(2): "请输入二进制数，只能使用 0、1 和一个小数点，可带正负号。"
            case .invalid: "请输入十进制数，只能使用数字和一个小数点，可带正负号。"
            case .tooLong: "输入过长，请缩短到 1100 个数字以内。"
            }
        }
    }
}
