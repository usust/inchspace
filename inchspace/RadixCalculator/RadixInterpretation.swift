import Foundation

nonisolated struct RadixCandidate: Identifiable, Equatable, Sendable {
    let title: String
    let value: String
    let detail: String

    var id: String { title }
}

nonisolated struct RadixInterpretation: Sendable {
    let bits: UInt64
    let width: Int
    let radix: Int
    let padding: Int
    let bytes: String
    let floatingPoint: RadixFloat?
    private let text: RadixCandidate?

    private struct InputError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    init(_ input: String, radix: Int = 0, width: Int = 0, littleEndian: Bool = false) throws {
        let parsed = try Self.parse(input, radix: radix)
        let widths = [8, 16, 32, 64]
        let resolvedWidth = width == 0 ? widths.first { $0 >= parsed.count } ?? 64 : width
        guard widths.contains(resolvedWidth) else {
            throw InputError(message: "请选择 8、16、32 或 64 位字长。")
        }
        guard parsed.count <= resolvedWidth else {
            throw InputError(message: "输入有 \(parsed.count) 位，超过所选的 \(resolvedWidth) 位。请增大字长或缩短输入。")
        }

        // Pad on the left to make a complete word, then reverse bytes within that word only.
        let word = littleEndian ? parsed.value.byteSwapped >> (64 - resolvedWidth) : parsed.value
        let octets = stride(from: resolvedWidth - 8, through: 0, by: -8).map { UInt8(truncatingIfNeeded: word >> $0) }
        self.bits = word
        self.width = resolvedWidth
        self.radix = parsed.radix
        self.padding = resolvedWidth - parsed.count
        self.bytes = octets.map { String(format: "%02X", $0) }.joined(separator: " ")
        self.floatingPoint = resolvedWidth == 8 ? nil : RadixFloat(bits: word, width: resolvedWidth)

        // A three-byte UTF-8 character needs a 32-bit word. Only discard padding we added ourselves.
        let padBytes = padding / 8
        self.text = Self.textCandidate(littleEndian ? octets.dropLast(padBytes) : octets.dropFirst(padBytes))
    }

    private static func parse(_ input: String, radix: Int) throws -> (value: UInt64, radix: Int, count: Int) {
        guard [0, 2, 16].contains(radix) else { throw InputError(message: "请选择二进制或十六进制。") }
        guard input.utf8.count <= 1024 else { throw InputError(message: "输入过长，请只保留要解读的 64 位数据。") }
        let source = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = source.prefix(2).lowercased()
        // In explicit HEX mode, 0B is a valid byte, including at the start of a sequence.
        let binaryPrefix = prefix == "0b" && radix != 16
        let hexPrefix = prefix == "0x"
        guard !(hexPrefix && radix == 2) else { throw InputError(message: "0x 是十六进制前缀，请切换进制。") }
        let body = source.dropFirst(binaryPrefix || hexPrefix ? 2 : 0).filter { !$0.isWhitespace }
        guard !body.isEmpty else { throw InputError(message: "请输入二进制位串或十六进制字节。") }
        guard body.first != "_", body.last != "_", !body.contains("__") else {
            throw InputError(message: "下划线只能用来分隔数字。")
        }
        let digits = body.filter { $0 != "_" }
        let onlyBits = digits.allSatisfy { $0 == "0" || $0 == "1" }
        let binary = radix == 2 || binaryPrefix || (radix == 0 && !hexPrefix && onlyBits)
        guard !binary || onlyBits else { throw InputError(message: "二进制只能包含 0 和 1。") }
        guard digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw InputError(message: "十六进制只能包含 0 至 9 和 A 至 F。")
        }
        let count = digits.utf8.count * (binary ? 1 : 4)
        let base = binary ? 2 : 16
        guard count <= 64, let value = UInt64(digits, radix: base) else {
            throw InputError(message: "输入有 \(count) 位，最多支持 64 位。前导零也计入字长。")
        }
        return (value, base, count)
    }

    private var signed: Int64 {
        Int64(bitPattern: bits << (64 - width)) >> (64 - width)
    }

    var candidates: [RadixCandidate] {
        var results = [
            RadixCandidate(title: "UInt\(width)", value: String(bits), detail: "无符号整数"),
            RadixCandidate(title: "Int\(width)", value: String(signed), detail: "有符号整数 · 补码")
        ]
        if let floatingPoint {
            results.append(RadixCandidate(title: "Float\(width)", value: floatingPoint.value,
                                          detail: "IEEE 754 · \(floatingPoint.classification)"))
        }
        if let text { results.append(text) }
        if let code = UInt32(exactly: bits), let scalar = Unicode.Scalar(code) {
            let point = String(format: "U+%04X", code)
            let visible = Self.printable(scalar) && !scalar.properties.isWhitespace
            results.append(RadixCandidate(title: "Unicode", value: visible ? String(scalar) : point,
                                          detail: visible ? "码点 \(point)" : "不可见码点"))
        }
        return results
    }

    private static func printable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: false
        default: true
        }
    }

    private static func textCandidate(_ bytes: ArraySlice<UInt8>) -> RadixCandidate? {
        guard let string = String(validating: bytes, as: UTF8.self), string.unicodeScalars.allSatisfy(printable),
              !string.allSatisfy(\.isWhitespace) else { return nil }
        let ascii = bytes.allSatisfy { $0 < 128 }
        return RadixCandidate(title: ascii ? "ASCII" : "UTF-8", value: string,
                              detail: ascii ? "可打印文本 · 兼容 UTF-8" : "可打印的 UTF-8 文本")
    }

    var hint: String {
        if let text {
            return "输入的字节可按 \(text.title) 读成可打印字符，建议先查看文本。"
        }
        guard let floatingPoint else { return "只有一个字节，可先对照有符号与无符号整数。" }
        if bits == 0 { return "所有位均为 0，可表示整数 0 或浮点正零。" }
        if bits <= 255 { return "只有最低字节非零，可先按小整数 \(bits) 查看。" }
        if (-255 ... -1).contains(signed) { return "高位连续为 1，按补码读作 \(signed)，可先查看 Int\(width)。" }
        if bits == 1 << (width - 1) { return "只有最高位为 1，可表示 Float\(width) 的负零或 Int\(width) 的最小值。" }
        if floatingPoint.exponent.allSatisfy({ $0 == "1" }) {
            return "指数位全为 1，可检查是否为 Float\(width) 的特殊值（\(floatingPoint.classification)）。"
        }
        if let number = Double(floatingPoint.value), (0.0001 ... 1_000_000).contains(abs(number)),
           floatingPoint.value.count <= 7 {
            return "按 Float\(width) 读作 \(floatingPoint.value)，十进制表示较短，可先查看浮点数。"
        }
        return "没有明显的类型线索，建议核对数据来源、字段定义和字节序。"
    }
}
