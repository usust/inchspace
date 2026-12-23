import AppKit

/// A read-only view of the current bit pattern. Bit zero is the least significant bit.
struct RadixBitSlice: Equatable {
    enum Format: String, CaseIterable {
        case binary = "二进制"
        case hex = "十六进制"
        case decimal = "无符号十进制"
    }

    let bits: UInt64
    let width: Int
    private(set) var start = 0
    private(set) var count = 8

    init?(_ register: RadixRegister) {
        guard register.isValid, !register.pending else { return nil }
        bits = register.bits
        width = register.width
    }

    var end: Int { start + count - 1 }
    var value: UInt64 { (bits >> start) & (UInt64.max >> (64 - count)) }

    mutating func setStart(_ index: Int) {
        start = min(max(index, 0), width - 1)
        count = min(count, width - start)
    }

    mutating func setCount(_ length: Int) {
        count = min(max(length, 1), width - start)
    }

    mutating func selectAll() {
        start = 0
        count = width
    }

    func text(_ format: Format) -> String {
        switch format {
        case .binary:
            let digits = String(value, radix: 2)
            return String(repeating: "0", count: count - digits.count) + digits
        case .hex:
            let digits = String(value, radix: 16, uppercase: true)
            return "0x" + String(repeating: "0", count: (count + 3) / 4 - digits.count) + digits
        case .decimal:
            return String(value)
        }
    }

    func isCurrent(_ register: RadixRegister) -> Bool {
        register.isValid && !register.pending && register.width == width && register.bits == bits
    }

    func copy(_ format: Format, displayed: Self, from register: RadixRegister, to pasteboard: NSPasteboard) -> Bool {
        guard self == displayed, isCurrent(register) else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text(format), forType: .string)
    }
}
