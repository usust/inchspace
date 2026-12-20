import XCTest
@testable import inchspace

@MainActor
final class RadixRegisterTests: XCTestCase {
    private func press(_ register: RadixRegister, _ keys: String...) {
        for key in keys { register.press(key) }
    }

    func testKeypadPreviewCommitChainAndStartFresh() {
        let register = RadixRegister()
        XCTAssertEqual(register.width, 32)
        XCTAssertTrue(register.signed)
        XCTAssertEqual(register.base, .decimal)
        press(register, "1", "2", "×", "(", "5", "−", "2", ")")
        XCTAssertEqual(register.value, "36")
        XCTAssertTrue(register.history.isEmpty)
        press(register, "=", "=")
        XCTAssertEqual(register.history.count, 1)
        XCTAssertEqual(register.expression, "36")
        press(register, "÷", "4", "=")
        XCTAssertEqual(register.expression, "9")
        press(register, "2", "00", "⌫")
        XCTAssertEqual(register.expression, "20")
        press(register, "±")
        XCTAssertEqual(register.value, "-20")
        press(register, "AC")
        XCTAssertEqual(register.bits, 0)
        XCTAssertTrue(register.expression.isEmpty)
        XCTAssertEqual(register.history.map(\.result), ["-20", "9", "36"])
    }

    func testInvalidEditsKeepTheLastValidPreviewUntilCorrected() {
        let register = RadixRegister()
        register.edit("84 / 2")
        XCTAssertEqual(register.bits, 42)
        register.edit("84 / ")
        XCTAssertTrue(register.pending)
        XCTAssertFalse(register.isValid)
        XCTAssertEqual(register.bits, 42)
        register.edit("84 / 0")
        XCTAssertFalse(register.pending)
        XCTAssertNotNil(register.error)
        XCTAssertFalse(register.accepts("MS"))
        press(register, "MS", "=")
        XCTAssertNil(register.memory)
        XCTAssertTrue(register.history.isEmpty)
        XCTAssertEqual(register.expression, "84 / 0")
        XCTAssertEqual(register.bits, 42)
        register.edit("84 / 4=")
        XCTAssertNil(register.error)
        XCTAssertEqual(register.bits, 21)
        XCTAssertEqual(register.history.first?.expression, "84 / 4")
        register.edit("215")
        XCTAssertEqual(register.expression, "5")
    }

    func testBaseSelectionFiltersKeysAndKeepsTheSameBits() {
        let register = RadixRegister()
        register.setWidth(8)
        register.useBase(.binary)
        for key in ["2", "A", "FF", "SWAP"] { XCTAssertFalse(register.accepts(key), key) }
        press(register, "1", "2", "A", "FF", "00", "1")
        XCTAssertEqual(register.expression, "1001")
        XCTAssertEqual(register.digits(.binary), "00001001")
        XCTAssertEqual(register.digits(.octal), "11")
        XCTAssertEqual(register.digits(.decimal), "9")
        XCTAssertEqual(register.digits(.hex), "09")
        register.useBase(.octal)
        XCTAssertFalse(register.accepts("8"))
        XCTAssertEqual(register.expression, "11")
        register.useBase(.hex)
        press(register, "FF", "AND", "8", "1", "=")
        XCTAssertEqual(register.bits, 0x81)
        press(register, "RoL")
        XCTAssertEqual(register.bits, 3)
        press(register, "RoR", "NOT")
        XCTAssertEqual(register.bits, 0x7E)
        register.setWidth(16)
        press(register, "SWAP")
        XCTAssertEqual(register.bits, 0x7E00)
    }

    func testPasteBackspaceRepeatedEqualsAndMidExpressionBaseChange() {
        let register = RadixRegister()
        register.display(1)
        register.replace("12")
        XCTAssertEqual(register.bits, 12)
        press(register, "XOR", "⌫")
        XCTAssertEqual(register.expression, "12")
        press(register, "+")
        register.useBase(.hex)
        press(register, "1", "=")
        XCTAssertEqual(register.bits, 13)
        register.edit("D=")
        XCTAssertEqual(register.history.count, 1)
        press(register, "AC", "NOT")
        XCTAssertEqual(register.bits, 0xFFFFFFFF)
    }

    func testChangingFormatsKeepsTypedAndKeypadOperandsAndPrecedence() {
        let register = RadixRegister()
        register.edit("10+")
        register.useBase(.hex)
        press(register, "1", "=")
        XCTAssertEqual(register.bits, 11)
        register.useBase(.decimal)
        press(register, "1", "0", "+", "3", "×")
        register.useBase(.hex)
        press(register, "4", "=")
        XCTAssertEqual(register.bits, 22)
        register.setWidth(8)
        press(register, "FF", "+")
        register.setWidth(16)
        press(register, "1", "=")
        XCTAssertEqual(register.bits, 0)
        register.edit("(FF + 0b10) AND ")
        register.useBase(.decimal)
        XCTAssertEqual(register.expression, "(255 + 2) AND ")
    }

    func testEchoesFromFocusedFieldDoNotResetResultAndMemoryStartsNewEntry() {
        let register = RadixRegister()
        register.setWidth(8)
        press(register, "±", "5")
        XCTAssertEqual(register.value, "-5")
        register.replace("200 / 2=")
        XCTAssertEqual(register.value, "-28")
        XCTAssertTrue(register.warning?.contains("补码") == true)
        register.edit(register.expression)
        XCTAssertTrue(register.warning?.contains("补码") == true)
        XCTAssertEqual(register.previous, "200 / 2 =")
        press(register, "5", "MS", "3", "M+", "MR")
        XCTAssertEqual(register.value, "8")
    }

    func testBitEditsSignAndWordSizeChanges() {
        let register = RadixRegister()
        register.setWidth(8)
        register.edit("0xFF")
        XCTAssertEqual(register.value, "-1")
        register.setSigned(false)
        XCTAssertEqual(register.value, "255")
        register.setWidth(16)
        XCTAssertEqual(register.bits, 0x00FF)
        register.setSigned(true)
        register.setWidth(8)
        XCTAssertNotNil(register.warning)
        XCTAssertEqual(register.value, "-1")
        register.setWidth(64)
        XCTAssertNil(register.warning)
        XCTAssertEqual(register.bits, UInt64.max)
        register.flip(63)
        XCTAssertEqual(register.value, String(Int64.max))
        register.flip(0)
        XCTAssertEqual(register.bits, UInt64(Int64.max) - 1)
        register.display(0)
        register.flip(63)
        XCTAssertEqual(register.value, String(Int64.min))
        XCTAssertTrue(register.history.isEmpty)
    }

    func testMemoryKeysAndRecallInsideExpression() {
        let register = RadixRegister()
        XCTAssertFalse(register.accepts("MR"))
        XCTAssertFalse(register.accepts("MC"))
        press(register, "1", "2", "MS", "AC", "3", "M+")
        XCTAssertEqual(register.memory?.bits, 15)
        XCTAssertEqual(register.value, "3")
        press(register, "AC", "5", "M−")
        XCTAssertEqual(register.memory?.bits, 10)
        press(register, "AC", "8", "+", "MR", "=")
        XCTAssertEqual(register.value, "18")
        press(register, "MR", "MC")
        XCTAssertEqual(register.value, "10")
        XCTAssertNil(register.memory)
        XCTAssertEqual(register.history.map(\.result), ["18"])
    }

    func testMemoryUsesCurrentWordSizeAndWarnsOnValueLoss() {
        let register = RadixRegister()
        register.setSigned(false)
        register.edit("0x1FF")
        press(register, "MS", "AC")
        register.setWidth(8)
        press(register, "MR")
        XCTAssertEqual(register.value, "255")
        XCTAssertNotNil(register.warning)
        press(register, "MS", "AC", "1", "M+")
        XCTAssertEqual(register.bits, 1)
        XCTAssertEqual(register.memory?.bits, 0)
        XCTAssertNotNil(register.warning)
        press(register, "AC", "MR")
        XCTAssertEqual(register.bits, 0)
        XCTAssertNil(register.warning)
    }

    func testHistoryRecallsTheOriginalWordAndBaseAndIsBounded() throws {
        let register = RadixRegister()
        register.setWidth(8)
        register.setSigned(false)
        register.useBase(.hex)
        press(register, "FF", "+", "1", "=")
        let entry = try XCTUnwrap(register.history.first)
        XCTAssertNotNil(register.warning)
        register.load(1, width: 64, signed: true, radix: 10)
        register.recall(entry)
        XCTAssertEqual(register.width, 8)
        XCTAssertFalse(register.signed)
        XCTAssertEqual(register.base, .hex)
        XCTAssertEqual(register.bits, 0)
        XCTAssertTrue(register.previous.contains(entry.expression))
        register.useBase(.decimal)
        for n in 1...51 { register.edit("\(n)=") }
        XCTAssertEqual(register.history.count, 50)
        XCTAssertEqual(register.history.first?.bits, 51)
        XCTAssertEqual(register.history.last?.bits, 2)
        register.clearHistory()
        XCTAssertTrue(register.history.isEmpty)
        XCTAssertEqual(register.bits, 51)
    }

    func testFloat32InspectionAndBitEditingKeepIndependentInputDrafts() throws {
        let calculator = RadixCalculator()
        calculator.register.setSigned(false)
        calculator.register.edit("42")
        calculator.page = .fraction
        calculator.fractionInput = "1.0"
        let result = try RadixFraction(calculator.fractionInput, radix: 10, precision: calculator.precision)
        let single = try XCTUnwrap(result.floats.first { $0.width == 32 })
        calculator.inputRadix = 16
        calculator.inputWidth = 8
        calculator.littleEndian = true
        calculator.inspect(single.bits, width: single.width)
        XCTAssertEqual(calculator.page, .interpretation)
        XCTAssertEqual(calculator.rawInput, "00111111 10000000 00000000 00000000")
        XCTAssertEqual(calculator.register.value, "42")
        let reading = try RadixInterpretation(calculator.rawInput, radix: calculator.inputRadix,
                                              width: calculator.inputWidth, littleEndian: calculator.littleEndian)
        XCTAssertEqual(reading.floatingPoint?.value, "1.0")
        calculator.load(reading)
        XCTAssertEqual(calculator.page, .integer)
        XCTAssertEqual(calculator.register.width, 32)
        XCTAssertFalse(calculator.register.signed)
        XCTAssertEqual(calculator.register.base, .hex)
        XCTAssertEqual(calculator.register.value, "3F800000")
        calculator.register.flip(31)
        calculator.inspect(calculator.register.bits, width: calculator.register.width)
        XCTAssertEqual(try RadixInterpretation(calculator.rawInput).floatingPoint?.value, "-1.0")
        XCTAssertEqual(calculator.fractionInput, "1.0")
    }

    func testFractionReversalAndLittleEndianExample() throws {
        let calculator = RadixCalculator()
        calculator.fractionInput = "-10.625"
        calculator.reverse(try RadixFraction(calculator.fractionInput, radix: 10, precision: 16))
        XCTAssertEqual(calculator.fractionRadix, 2)
        XCTAssertEqual(calculator.fractionInput, "-1010.101")
        calculator.read("00 00 80 3F", littleEndian: true)
        let reading = try RadixInterpretation(calculator.rawInput, littleEndian: calculator.littleEndian)
        calculator.load(reading)
        XCTAssertEqual(calculator.register.bits, 0x3F800000)
        calculator.page = .fraction
        XCTAssertEqual(calculator.fractionInput, "-1010.101")
        calculator.fractionRadix = 10
        XCTAssertEqual(calculator.fractionInput, "-10.625")
    }

    func testDecodedFloatUsesStoredPrecisionWhenConvertedToBinaryFraction() throws {
        let calculator = RadixCalculator()
        calculator.read("0x3DCCCCCD")
        let single = try XCTUnwrap(RadixInterpretation(calculator.rawInput).floatingPoint)
        calculator.convert(single)
        XCTAssertEqual(calculator.page, .fraction)
        XCTAssertEqual(calculator.decimalInput, "0.100000001490116119384765625")
        let converted = try RadixFraction(calculator.fractionInput, radix: 10, precision: 32)
        XCTAssertTrue(converted.exact)
        XCTAssertEqual(converted.floats[1].bits, 0x3DCCCCCD)
        XCTAssertEqual(calculator.rawInput, "0x3DCCCCCD")
        calculator.read("0x7FC00000")
        calculator.convert(try XCTUnwrap(RadixInterpretation(calculator.rawInput).floatingPoint))
        XCTAssertEqual(calculator.page, .interpretation)
        XCTAssertEqual(calculator.decimalInput, single.exactValue)
    }
}
