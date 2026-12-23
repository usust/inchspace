import AppKit
import XCTest
@testable import inchspace

@MainActor
final class RadixBitSliceTests: XCTestCase {
    func testCrossByteSelectionUsesLowBitZeroAndCopiesUnformattedDigits() throws {
        let register = RadixRegister()
        register.load(0xB4D2, width: 16, signed: true, radix: 16)
        var slice = try XCTUnwrap(RadixBitSlice(register))
        XCTAssertEqual(slice.start, 0)
        XCTAssertEqual(slice.count, 8)
        XCTAssertEqual(slice.text(.hex), "0xD2")
        slice.setStart(4)
        XCTAssertEqual(slice.end, 11)
        XCTAssertEqual(slice.value, 77)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for (format, expected) in [(RadixBitSlice.Format.binary, "01001101"), (.hex, "0x4D"), (.decimal, "77")] {
            XCTAssertEqual(slice.text(format), expected)
            XCTAssertTrue(slice.copy(format, displayed: slice, from: register, to: board))
            XCTAssertEqual(board.string(forType: .string), expected)
        }
    }

    func testEverySupportedRangeRetainsItsBitAndNibbleWidths() throws {
        let register = RadixRegister()
        for width in [8, 16, 32, 64] {
            register.load(0xB4D2_0000_0000_0001, width: width, signed: false, radix: 16)
            let original = register.digits(.binary)
            var slice = try XCTUnwrap(RadixBitSlice(register))
            for start in 0..<width {
                slice.setStart(start)
                for length in 1...(width - start) {
                    slice.setCount(length)
                    let expected = String(original.dropLast(start).suffix(length))
                    XCTAssertEqual(slice.text(.binary), expected)
                    XCTAssertEqual(slice.text(.hex).count, 2 + (length + 3) / 4)
                    XCTAssertEqual(UInt64(slice.text(.hex).dropFirst(2), radix: 16), UInt64(expected, radix: 2))
                    XCTAssertEqual(UInt64(slice.text(.decimal)), UInt64(expected, radix: 2))
                }
            }
        }
    }

    func testFull64BitUnsignedPrecisionAndSingleSignBit() throws {
        let register = RadixRegister()
        register.setWidth(64)
        register.replace("-1")
        var slice = try XCTUnwrap(RadixBitSlice(register))
        slice.selectAll()
        XCTAssertEqual(slice.text(.decimal), "18446744073709551615")
        XCTAssertEqual(slice.text(.binary), String(repeating: "1", count: 64))
        XCTAssertEqual(slice.text(.hex), "0xFFFFFFFFFFFFFFFF")
        slice.setStart(63)
        XCTAssertEqual(slice.count, 1)
        XCTAssertEqual(slice.end, 63)
        XCTAssertEqual(slice.value, 1)
        XCTAssertEqual(register.value, "-1")
    }

    func testBoundsAndLeadingZerosOnNonNibbleSelection() throws {
        let register = RadixRegister()
        register.load(1, width: 16, signed: true, radix: 10)
        var slice = try XCTUnwrap(RadixBitSlice(register))
        slice.setStart(.min)
        slice.setCount(9)
        XCTAssertEqual(slice.text(.binary), "000000001")
        XCTAssertEqual(slice.text(.hex), "0x001")
        slice.setStart(.max)
        slice.setCount(.max)
        XCTAssertEqual(slice.start, 15)
        XCTAssertEqual(slice.end, 15)
        XCTAssertEqual(slice.text(.binary), "0")
        slice.setStart(0)
        slice.setCount(.min)
        XCTAssertEqual(slice.text(.binary), "1")
    }

    func testReadAndCopyCannotModifyExpressionHistoryMemoryOrSettings() throws {
        let register = RadixRegister()
        register.setWidth(16)
        register.replace("7+2=")
        register.press("MS")
        register.replace("123+4")
        register.showsBits = false
        let history = register.history.map(\.id)
        let memory = register.memory?.id
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var slice = try XCTUnwrap(RadixBitSlice(register))
        slice.setStart(3)
        slice.setCount(5)
        XCTAssertTrue(slice.copy(.binary, displayed: slice, from: register, to: board))
        XCTAssertEqual(register.history.map(\.id), history)
        XCTAssertEqual(register.memory?.id, memory)
        XCTAssertEqual(register.bits, 127)
        XCTAssertEqual(register.expression, "123+4")
        XCTAssertFalse(register.showsBits)
        XCTAssertEqual(register.base, .decimal)
        XCTAssertTrue(register.signed)
        XCTAssertEqual(register.width, 16)
    }

    func testPendingInvalidChangedSourceOrSelectionNeverWritesToPasteboard() throws {
        let register = RadixRegister()
        register.load(42, width: 16, signed: false, radix: 10)
        let old = try XCTUnwrap(RadixBitSlice(register))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString("untouched", forType: .string))
        let initialChange = board.changeCount
        var selection = old
        selection.setStart(1)
        XCTAssertFalse(selection.copy(.hex, displayed: old, from: register, to: board))
        for text in ["42 +", "42 / 0"] {
            register.replace(text)
            XCTAssertEqual(register.bits, 42)
            XCTAssertNil(RadixBitSlice(register))
            XCTAssertFalse(old.copy(.hex, displayed: old, from: register, to: board))
        }
        register.display(0x102A)
        XCTAssertEqual(RadixBitSlice(register)?.value, old.value)
        XCTAssertFalse(old.copy(.binary, displayed: old, from: register, to: board))
        register.load(42, width: 32, signed: false, radix: 10)
        XCTAssertFalse(old.copy(.decimal, displayed: old, from: register, to: board))
        XCTAssertEqual(board.changeCount, initialChange)
        XCTAssertEqual(board.string(forType: .string), "untouched")
    }
}
