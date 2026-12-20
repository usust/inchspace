import Foundation

/// An IEEE 754 word shared by the fraction converter and the bit inspector.
nonisolated struct RadixFloat: Sendable {
    let bits: UInt64
    let width: Int
    let sign: String
    let exponent: String
    let fraction: String
    let classification: String
    let value: String
    let storedValue: String
    let exactValue: String
    let rounding: String?
    var isFinite: Bool { exponent.contains("0") }

    init(bits raw: UInt64, width requestedWidth: Int, original: String? = nil) {
        width = [16, 32, 64].contains(requestedWidth) ? requestedWidth : 64
        bits = raw & (UInt64.max >> (64 - width))
        let exponentCount = width == 16 ? 5 : (width == 32 ? 8 : 11)
        let negative = bits >> (width - 1) == 1
        let digits = String(bits, radix: 2)
        let padded = String(repeating: "0", count: width - digits.count) + digits
        sign = negative ? "1" : "0"
        exponent = String(padded.dropFirst().prefix(exponentCount))
        fraction = String(padded.dropFirst(1 + exponentCount))

        if !exponent.contains("0") {
            let nan = fraction.contains("1")
            classification = nan ? "NaN" : (negative ? "负无穷" : "正无穷")
            value = nan ? "NaN" : (negative ? "-∞" : "+∞")
            storedValue = value
            exactValue = value
            rounding = original == nil ? nil : "上溢至无穷"
            return
        }

        let number: Double
        switch width {
        case 16:
            // Float16 is unavailable on Intel Macs. Decode the fraction and implicit bit directly.
            let biased = Int(bits >> 10 & 31)
            let significand = Double(bits & 1023) + (biased == 0 ? 0 : 1024)
            number = Double(sign: negative ? .minus : .plus, exponent: max(1, biased) - 25, significand: significand)
        case 32: number = Double(Float(bitPattern: UInt32(bits)))
        default: number = Double(bitPattern: bits)
        }
        let subnormal = !number.isZero && !exponent.contains("1")
        if number.isZero { classification = negative ? "负零" : "正零" }
        else { classification = subnormal ? "次正规数" : "正规数" }
        value = width == 64 ? String(number) : String(Float(number))

        // The lowest set bit is 2^(exponent - significandWidth). A denominator of 2^n
        // needs exactly n decimal places. Widening a stored Float16 or Float is lossless.
        let places = number.isZero ? 0 : max(0, number.significandWidth - number.exponent)
        // nil keeps printf semantics, including a period even in decimal-comma locales.
        exactValue = String(format: "%.*f", locale: nil, Int32(places), number)
        if exactValue.count <= 24 {
            storedValue = places == 0 ? exactValue + ".0" : exactValue
        } else {
            storedValue = String(format: "%.17g", locale: nil, number)
        }
        if let original, original != exactValue {
            if number.isZero { rounding = "下溢至零" }
            else { rounding = subnormal ? "下溢并舍入" : "已舍入" }
        } else {
            rounding = nil
        }
    }
}
