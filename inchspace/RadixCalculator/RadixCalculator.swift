import Foundation
import Observation

/// One session per main window. Inputs and history survive tool navigation but never go to disk.
@Observable
final class RadixCalculator {
    enum Page: String, CaseIterable {
        case integer = "整数计算", fraction = "小数转换", interpretation = "类型推测"
    }

    var page = Page.integer
    let register = RadixRegister()

    var fractionRadix = 10
    var precision = 32
    var decimalInput = "10.625"
    var binaryInput = "1010.101"
    var fractionInput: String {
        get { fractionRadix == 10 ? decimalInput : binaryInput }
        set {
            if fractionRadix == 10 { decimalInput = newValue }
            else { binaryInput = newValue }
        }
    }

    var rawInput = "00111111 10000000 00000000 00000000"
    var inputRadix = 0
    var inputWidth = 0
    var littleEndian = false

    func reverse(_ fraction: RadixFraction) {
        fractionRadix = fractionRadix == 10 ? 2 : 10
        fractionInput = fractionRadix == 10 ? fraction.decimal : fraction.binary
    }

    func inspect(_ bits: UInt64, width: Int) {
        let binary = RadixInteger(width: width, signed: false).format(bits, radix: 2, padded: true)
        read(binary.groupedDigits(8))
    }

    func read(_ input: String, littleEndian: Bool = false) {
        rawInput = input
        inputWidth = 0
        inputRadix = 0
        self.littleEndian = littleEndian
        page = .interpretation
    }

    func load(_ interpretation: RadixInterpretation) {
        register.load(interpretation.bits, width: interpretation.width, signed: register.signed, radix: 16)
        page = .integer
    }

    func convert(_ number: RadixFloat) {
        guard number.isFinite else { return }
        fractionRadix = 10
        decimalInput = number.exactValue
        page = .fraction
    }
}

extension String {
    /// Group from the low end, including a partial leading octal group.
    func groupedDigits(_ size: Int) -> String {
        let length = count
        var output = ""
        for (index, digit) in enumerated() {
            if index > 0, (length - index).isMultiple(of: size) { output.append(" ") }
            output.append(digit)
        }
        return output
    }
}
