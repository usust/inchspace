import Foundation

nonisolated struct RadixResult: Equatable, Sendable {
    let bits: UInt64
    let overflow: Bool
    var reinterpretedDecimal = false
}

/// The register always contains raw bits. Only arithmetic and decimal display use signedness.
nonisolated struct RadixInteger: Sendable {
    let width: Int
    let signed: Bool

    init(width: Int, signed: Bool) {
        self.width = [8, 16, 32, 64].contains(width) ? width : 32
        self.signed = signed
    }

    var mask: UInt64 { UInt64.max >> (64 - width) }

    func format(_ bits: UInt64, radix: Int, padded: Bool = false) -> String {
        guard [2, 8, 16].contains(radix) else { return String(number(bits & mask)) }
        let digits = String(bits & mask, radix: radix, uppercase: true)
        guard padded else { return digits }
        return String(repeating: "0", count: String(mask, radix: radix).count - digits.count) + digits
    }

    func resized(_ bits: UInt64, to width: Int) -> RadixResult {
        RadixInteger(width: width, signed: signed).wrapped(number(bits & mask))
    }

    func accumulate(_ memory: UInt64, _ bits: UInt64, subtract: Bool) -> RadixResult {
        let lhs = number(memory & mask), rhs = number(bits & mask)
        return wrapped(subtract ? lhs - rhs : lhs + rhs)
    }

    func evaluate(_ expression: String, radix: Int) throws -> RadixResult {
        guard [2, 8, 10, 16].contains(radix) else { throw CalculationError("请选择二、八、十或十六进制。") }
        guard expression.utf8.count <= 4096 else { throw CalculationError("表达式过长，请分步计算。") }
        var parser = IntegerExpression(word: self, radix: radix, input: expression[...])
        return try parser.evaluate()
    }

    /// Preserve operators, grouping and precedence when changing format partway through a calculation.
    func convertedDraft(_ draft: String, radix: Int, to target: RadixInteger, newRadix: Int) -> String {
        guard draft.utf8.count <= 4096 else { return draft }
        var parser = IntegerExpression(word: self, radix: radix, input: draft[...], literals: [])
        // An unfinished expression ends with a missing operand or a missing close parenthesis.
        _ = try? parser.evaluate()
        guard parser.input.isEmpty, let literals = parser.literals else { return draft }
        var output = ""
        var start = draft.startIndex
        for (range, bits) in literals {
            output += draft[start..<range.lowerBound]
            output += target.format(resized(bits, to: target.width).bits, radix: newRadix)
            start = range.upperBound
        }
        output += draft[start...]
        return output
    }

    // Int128 can represent every UInt64, its negative, and Int64.min / -1.
    fileprivate func signExtended(_ bits: UInt64) -> Int128 {
        bits > mask >> 1 ? Int128(bits) - Int128(mask) - 1 : Int128(bits)
    }

    fileprivate func number(_ bits: UInt64) -> Int128 {
        signed ? signExtended(bits) : Int128(bits)
    }

    fileprivate func wrapped(_ value: Int128) -> RadixResult {
        let bits = UInt64(truncatingIfNeeded: value) & mask
        return RadixResult(bits: bits, overflow: number(bits) != value)
    }
}

private nonisolated struct CalculationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private nonisolated struct IntegerExpression {
    let word: RadixInteger
    let radix: Int
    var input: Substring
    var overflow = false
    var reinterpretedDecimal = false
    var literals: [(Range<String.Index>, UInt64)]?

    // C precedence, with the complemented operators on the same level as their counterparts.
    private static let operators: [(symbol: String, precedence: Int)] = [
        ("|", 1), ("OR", 1), ("NOR", 1), ("^", 2), ("XOR", 2), ("XNOR", 2),
        ("&", 3), ("AND", 3), ("NAND", 3), ("<<", 4), (">>>", 4), (">>", 4),
        ("+", 5), ("-", 5), ("−", 5), ("*", 6), ("×", 6), ("/", 6), ("÷", 6), ("%", 6), ("MOD", 6)
    ]
    private static let unary = ["+", "-", "−", "NEG", "~", "NOT", "ROL", "ROR", "SWAP"]

    mutating func evaluate() throws -> RadixResult {
        let bits = try expression(minimum: 1, depth: 0)
        if input.first == ")" { throw CalculationError("多了一个右括号。") }
        guard input.isEmpty else { throw CalculationError("请检查数字、进制和运算符。") }
        return RadixResult(bits: bits, overflow: overflow, reinterpretedDecimal: reinterpretedDecimal)
    }

    private mutating func expression(minimum: Int, depth: Int) throws -> UInt64 {
        guard depth < 64 else { throw CalculationError("表达式嵌套过深，请分步计算。") }
        input = input.drop(while: \.isWhitespace)
        var lhs = try operand(depth: depth)
        while true {
            input = input.drop(while: \.isWhitespace)
            let start = input.prefix(4).uppercased()
            guard let op = Self.operators.first(where: { start.hasPrefix($0.symbol) }),
                  op.precedence >= minimum else { return lhs }
            input = input.dropFirst(op.symbol.count)
            switch op.symbol {
            case "<<", ">>", ">>>":
                let count = try shiftCount(minimum: op.precedence + 1, depth: depth + 1)
                if op.symbol == "<<" { lhs = checked(word.number(lhs) << count) }
                else if op.symbol == ">>>" { lhs >>= count }
                else { lhs = UInt64(truncatingIfNeeded: word.signExtended(lhs) >> count) & word.mask }
            default:
                let rhs = try expression(minimum: op.precedence + 1, depth: depth + 1)
                lhs = try apply(op.symbol, lhs, rhs)
            }
        }
    }

    // A count must be valid before wrapping. Otherwise e.g. -255 would shift by 1 in a byte.
    private mutating func shiftCount(minimum: Int, depth: Int) throws -> Int {
        let previousOverflow = overflow
        overflow = false
        let count = try expression(minimum: minimum, depth: depth)
        guard !overflow, count < word.width else {
            throw CalculationError("移位数必须在 0 到 \(word.width - 1) 之间。")
        }
        overflow = previousOverflow
        return Int(count)
    }

    private mutating func operand(depth: Int) throws -> UInt64 {
        let startIndex = input.startIndex
        let start = input.prefix(4).uppercased()
        let op = Self.unary.first(where: start.hasPrefix)
        if let op {
            input = input.dropFirst(op.count).drop(while: \.isWhitespace)
            if (op == "-" || op == "−"), input.first?.hexDigitValue != nil {
                return try literal(negativeStart: startIndex)
            }
        }

        let value: UInt64
        var count = 1
        if input.first == "(" {
            input.removeFirst()
            value = try expression(minimum: 1, depth: depth + 1)
            if (op == "ROL" || op == "ROR"), input.first == "," {
                input.removeFirst()
                count = try shiftCount(minimum: 1, depth: depth + 1)
            }
            guard input.first == ")" else { throw CalculationError("缺少右括号。") }
            input.removeFirst()
        } else if op != nil {
            value = try expression(minimum: 7, depth: depth + 1)
        } else {
            return try literal()
        }

        switch op {
        case nil, "+": return value
        case "-", "−", "NEG": return checked(-word.number(value))
        case "~", "NOT": return value ^ word.mask
        case "ROL", "ROR":
            let left = op == "ROL" ? count : word.width - count
            return (value << left & word.mask) | (value >> (word.width - left))
        case "SWAP": return value.byteSwapped >> (64 - word.width)
        default: throw CalculationError("未知的运算符。")
        }
    }

    private mutating func literal(negativeStart: String.Index? = nil) throws -> UInt64 {
        let lowerBound = negativeStart ?? input.startIndex
        var end = input.startIndex
        // Don't consume the start of a compact expression such as 0XOR1 as a numeric prefix.
        let start = input.prefix(5).uppercased()
        let prefix: Int? = switch input.prefix(2) {
        case "0x", "0X": start.hasPrefix("0XOR") || start.hasPrefix("0XNOR") ? nil : 16
        case "0o", "0O": start.hasPrefix("0OR") ? nil : 8
        // In HEX, 0B… can be a padded uppercase value generated by format(). Use 0b for binary.
        case "0b": 2
        case "0B" where radix != 16: 2
        default: nil
        }
        if prefix != nil { input = input.dropFirst(2) }
        let base = prefix ?? radix
        var digits = ""
        var separator = false
        while let ch = input.first {
            if ch.isWhitespace {
                input.removeFirst()
                continue
            }
            if ch == "_" {
                guard !digits.isEmpty, !separator else { throw CalculationError("下划线只能放在数字之间。") }
                separator = true
            } else {
                if (ch == "A" || ch == "a") && input.prefix(3).uppercased() == "AND" { break }
                guard ch.isASCII, let digit = ch.hexDigitValue else { break }
                guard digit < base else { throw CalculationError("\(base) 进制不能包含“\(ch)”。") }
                digits.append(ch)
                end = input.index(after: input.startIndex)
                separator = false
            }
            input.removeFirst()
        }
        guard !digits.isEmpty else { throw CalculationError("请输入有效的 \(base) 进制整数。") }
        guard !separator else { throw CalculationError("下划线只能放在数字之间。") }
        guard let bits = UInt64(digits, radix: base), bits <= word.mask else {
            throw CalculationError("数字超出 \(word.width) 位范围，请增大字长或检查输入。")
        }
        let value: UInt64
        if negativeStart != nil {
            // Treat a signed literal as sign and magnitude, so -128 and -0x80 behave identically.
            if word.signed, bits > (word.mask >> 1) + 1 {
                throw CalculationError("负数超出 \(word.width) 位有符号范围。")
            }
            value = checked(-Int128(bits))
        } else {
            if base == 10 && word.signed && bits > word.mask >> 1 { reinterpretedDecimal = true }
            value = bits
        }
        literals?.append((lowerBound..<end, value))
        return value
    }

    private mutating func checked(_ value: Int128) -> UInt64 {
        let result = word.wrapped(value)
        overflow = overflow || result.overflow
        return result.bits
    }

    private mutating func apply(_ op: String, _ lhs: UInt64, _ rhs: UInt64) throws -> UInt64 {
        let a = word.number(lhs), b = word.number(rhs)
        switch op {
        case "+": return checked(a + b)
        case "-", "−": return checked(a - b)
        case "*", "×":
            let product = a.multipliedReportingOverflow(by: b)
            overflow = overflow || product.overflow
            return checked(product.partialValue)
        case "/", "÷", "%", "MOD":
            guard b != 0 else { throw CalculationError("除数不能为零。") }
            return checked(op == "%" || op == "MOD" ? a % b : a / b)
        case "&", "AND": return lhs & rhs
        case "NAND": return (lhs & rhs) ^ word.mask
        case "|", "OR": return lhs | rhs
        case "NOR": return (lhs | rhs) ^ word.mask
        case "^", "XOR": return lhs ^ rhs
        case "XNOR": return (lhs ^ rhs) ^ word.mask
        default: throw CalculationError("未知的运算符。")
        }
    }
}
