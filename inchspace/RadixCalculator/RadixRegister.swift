import Foundation
import Observation

enum RadixBase: Int, CaseIterable {
    case hex = 16, decimal = 10, octal = 8, binary = 2

    var label: String {
        switch self {
        case .hex: "HEX"
        case .decimal: "DEC"
        case .octal: "OCT"
        case .binary: "BIN"
        }
    }

    var title: String {
        switch self {
        case .hex: "十六进制"
        case .decimal: "十进制"
        case .octal: "八进制"
        case .binary: "二进制"
        }
    }
}

@Observable
final class RadixRegister {
    struct Entry: Identifiable {
        let id = UUID()
        let expression: String
        let word: RadixInteger
        let base: RadixBase
        let bits: UInt64
        var result: String { word.format(bits, radix: base.rawValue) }
    }

    private(set) var width = 32
    private(set) var signed = true
    private(set) var base = RadixBase.decimal
    private(set) var bits: UInt64 = 0
    private(set) var expression = ""
    private(set) var error: String?
    private(set) var pending = false
    private(set) var warning: String?
    private(set) var previous = ""
    private(set) var history: [Entry] = []
    private(set) var memory: Entry?
    private var showingResult = false
    var showsBits = true

    var word: RadixInteger { RadixInteger(width: width, signed: signed) }
    var value: String { word.format(bits, radix: base.rawValue) }
    var isValid: Bool { error == nil }

    func digits(_ base: RadixBase) -> String {
        word.format(bits, radix: base.rawValue, padded: base == .binary || base == .hex)
    }

    // Evaluate a live preview. Incomplete or invalid edits never replace the last valid bit pattern.
    func edit(_ input: String) {
        // A focused macOS field can echo a value just set by the keypad.
        guard input != expression else { return }
        if showingResult {
            if input == expression + "=" { return }
            if input.hasPrefix(expression), input.count == expression.count + 1,
               let digit = input.last, digit.isHexDigit || digit == "(" {
                replace(String(digit))
                return
            }
        }
        replace(input)
    }

    func replace(_ input: String) {
        let commit = input.hasSuffix("=")
        previous = ""
        showingResult = false
        expression = commit ? String(input.dropLast()) : input
        evaluate(commit: commit)
    }

    func calculate() {
        guard !showingResult else { return }
        evaluate(commit: true)
    }

    private func evaluate(commit: Bool) {
        warning = nil
        pending = false
        do {
            let result = try word.evaluate(expression.isEmpty ? "0" : expression, radix: base.rawValue)
            error = nil
            bits = result.bits
            if result.overflow { warning = "运算溢出，已保留低 \(width) 位。" }
            else if result.reinterpretedDecimal { warning = "十进制输入超出有符号范围，已按 \(width) 位补码解读。" }
            if commit, !showingResult, !expression.isEmpty {
                history.insert(Entry(expression: expression, word: word, base: base, bits: bits), at: 0)
                if history.count > 50 { history.removeLast() }
                previous = expression + " ="
                expression = value
                showingResult = true
            }
        } catch {
            self.error = error.localizedDescription
            guard !commit, expression.utf8.count <= 4096 else { return }
            let source = expression.trimmingCharacters(in: .whitespacesAndNewlines)
            pending = (source.last.map { "+-−*/×÷%&|^~<>(".contains($0) } == true ||
                ["AND", "OR", "MOD", "NOT"].contains(where: source.uppercased().hasSuffix))
        }
    }

    func useBase(_ next: RadixBase) {
        guard base != next else { return }
        configure(word: word, base: next)
    }

    func setSigned(_ next: Bool) {
        configure(word: RadixInteger(width: width, signed: next), base: base)
    }

    func setWidth(_ next: Int) {
        configure(word: RadixInteger(width: next, signed: signed), base: base)
    }

    private func configure(word next: RadixInteger, base newBase: RadixBase) {
        let resized = word.resized(bits, to: next.width)
        if pending {
            expression = word.convertedDraft(expression, radix: base.rawValue, to: next, newRadix: newBase.rawValue)
        }
        width = next.width
        signed = next.signed
        base = newBase
        bits = resized.bits
        guard !expression.isEmpty else { return }
        if !isValid { evaluate(commit: false) }
        else { display(bits) }
        if resized.overflow { warning = "缩短字长改变了数值，已保留低 \(width) 位。" }
    }

    func load(_ bits: UInt64, width: Int, signed: Bool, radix: Int) {
        self.width = RadixInteger(width: width, signed: signed).width
        self.signed = signed
        self.base = RadixBase(rawValue: radix) ?? .decimal
        display(bits)
    }

    func display(_ raw: UInt64, warning: String? = nil) {
        bits = raw & word.mask
        expression = value
        showingResult = true
        previous = ""
        error = nil
        pending = false
        self.warning = warning
    }

    func flip(_ bit: Int) { display(bits ^ (1 << bit)) }

    func recall(_ entry: Entry) {
        load(entry.bits, width: entry.word.width, signed: entry.word.signed, radix: entry.base.rawValue)
        previous = entry.expression + " ="
    }

    func clearHistory() { history.removeAll() }

    private var trailingOperator: String? {
        [" + ", " − ", " × ", " ÷ ", " mod ", " AND ", " OR ", " XOR ", " NOR ", " NAND ", " XNOR ",
         " << ", " >> ", " >>> "].first(where: expression.hasSuffix)
    }

    func accepts(_ key: String) -> Bool {
        if let digit = key.first?.hexDigitValue, key.allSatisfy(\.isHexDigit), key != "AC" {
            return digit < base.rawValue
        }
        switch key {
        case "SWAP": return isValid && width > 8
        case "RoL", "RoR", "MS", "M+", "M−": return isValid
        case "MC", "MR": return memory != nil
        default: return true
        }
    }

    func press(_ key: String) {
        guard accepts(key) else { return }
        switch key {
        case "AC": edit("")
        case "⌫": replace(String(expression.dropLast(trailingOperator?.count ?? 1)))
        case "=": calculate()
        case "MC": memory = nil
        case "MR":
            if let recalled = recalledValue {
                if isValid { display(recalled.bits) }
                else { edit(expression + word.format(recalled.bits, radix: base.rawValue)) }
                if recalled.overflow { warning = "存储值超出当前字长，已保留低 \(width) 位。" }
            }
        case "MS", "M+", "M−": store(key)
        case "NOT", "±", "RoL", "RoR", "SWAP":
            if !isValid || (expression.isEmpty && key == "±") {
                if key == "±" { edit(expression.hasSuffix("-") ? String(expression.dropLast()) : expression + "-") }
                else if key == "NOT" { edit(expression + "~") }
                return
            }
            let operation = key == "±" ? "NEG" : key
            replace("\(operation)(\(expression.isEmpty ? "0" : expression))")
            calculate()
        case ")": edit(expression + key)
        case "(", "00", "FF": replace(showingResult ? key : expression + key)
        case _ where key.count == 1 && key.first?.isHexDigit == true: replace(showingResult ? key : expression + key)
        default:
            let lhs = expression.isEmpty && key != "−" ? "0" : expression
            edit(lhs + " \(key) ")
        }
    }

    private var recalledValue: RadixResult? {
        memory.map { $0.word.resized($0.bits, to: width) }
    }

    private func store(_ key: String) {
        var stored = bits
        var message: String?
        if key != "MS" {
            let recalled = recalledValue
            let result = word.accumulate(recalled?.bits ?? 0, bits, subtract: key == "M−")
            stored = result.bits
            if result.overflow || recalled?.overflow == true { message = "存储运算溢出，已保留低 \(width) 位。" }
        }
        memory = Entry(expression: expression, word: word, base: base, bits: stored)
        display(bits, warning: message)
    }
}
