import XCTest
@testable import inchspace

final class RadixIntegerTests: XCTestCase {
    private let byte = RadixInteger(width: 8, signed: false)
    private let signedByte = RadixInteger(width: 8, signed: true)

    func testAllBytePatternsRoundTripIncludingPaddedHexWithLeading0B() throws {
        for word in [byte, signedByte] {
            for radix in [2, 8, 10, 16] {
                for bits in 0...word.mask {
                    let text = word.format(bits, radix: radix, padded: true)
                    XCTAssertEqual(try word.evaluate(text, radix: radix), .init(bits: bits, overflow: false), text)
                }
            }
        }
        XCTAssertEqual(byte.format(5, radix: 2, padded: true), "00000101")
        XCTAssertEqual(signedByte.format(255, radix: 10), "-1")
        XCTAssertEqual(byte.format(255, radix: 10), "255")
        XCTAssertEqual(try byte.evaluate("0b11", radix: 16).bits, 3)
        XCTAssertEqual(try byte.evaluate("0B11", radix: 10).bits, 3)
    }

    func testFullWidthArithmeticAndSignedMinimum() throws {
        let word = RadixInteger(width: 64, signed: false)
        let signed = RadixInteger(width: 64, signed: true)
        let max = "18446744073709551615", min = "-9223372036854775808"
        XCTAssertEqual(word.format(.max, radix: 10), max)
        XCTAssertEqual(try word.evaluate("0xFFFF_FFFF_FFFF_FFFF", radix: 10).bits, UInt64.max)
        XCTAssertEqual(try word.evaluate("\(max) * \(max)", radix: 10), .init(bits: 1, overflow: true))
        XCTAssertEqual(try word.evaluate("\(max) + 1", radix: 10), .init(bits: 0, overflow: true))
        XCTAssertEqual(try word.evaluate("1 << 63", radix: 10), .init(bits: 1 << 63, overflow: false))
        XCTAssertEqual(signed.format(1 << 63, radix: 10), min)
        XCTAssertEqual(try signed.evaluate(min, radix: 10), .init(bits: 1 << 63, overflow: false))
        XCTAssertEqual(try signed.evaluate("\(min) / -1", radix: 10), .init(bits: 1 << 63, overflow: true))
        XCTAssertEqual(try signed.evaluate("\(min) mod -1", radix: 10).bits, 0)
        XCTAssertEqual(try signed.evaluate("-(-128)", radix: 10), .init(bits: 128, overflow: false))
        XCTAssertThrowsError(try word.evaluate("18446744073709551616", radix: 10))
        XCTAssertThrowsError(try signed.evaluate("-9223372036854775809", radix: 10))
    }

    func testResizingChecksValueLossIncludingChangedSign() {
        let word = RadixInteger(width: 16, signed: true)
        XCTAssertEqual(signedByte.resized(0x81, to: 64), .init(bits: 0xFFFF_FFFF_FFFF_FF81, overflow: false))
        XCTAssertEqual(byte.resized(0x81, to: 16), .init(bits: 0x81, overflow: false))
        XCTAssertEqual(word.resized(0xFF81, to: 8), .init(bits: 0x81, overflow: false))
        XCTAssertEqual(word.resized(0x0081, to: 8), .init(bits: 0x81, overflow: true))
        XCTAssertEqual(word.resized(0x1234, to: 8), .init(bits: 0x34, overflow: true))
    }

    func testArithmeticPrecedenceGroupingAndWrappingEachStep() throws {
        XCTAssertEqual(try byte.evaluate("(0xA + 0o10) × 0b0000 0011 − 1_2 ÷ 3", radix: 10).bits, 50)
        XCTAssertEqual(try byte.evaluate("20 - 8 - 1 << 1 + 1", radix: 10).bits, 44)
        XCTAssertEqual(try byte.evaluate("1 | 6 ^ 2 & 3", radix: 10).bits, 5)
        XCTAssertEqual(try byte.evaluate("(255 + 1) / 2", radix: 10), .init(bits: 0, overflow: true))
        XCTAssertEqual(try byte.evaluate("0 - 1", radix: 10), .init(bits: 255, overflow: true))
        XCTAssertEqual(try signedByte.evaluate("127 + 1", radix: 10), .init(bits: 128, overflow: true))
        XCTAssertEqual(try signedByte.evaluate("neg(-128)", radix: 10), .init(bits: 128, overflow: true))
        XCTAssertEqual(try signedByte.evaluate("-7 / 3", radix: 10), .init(bits: 254, overflow: false))
        XCTAssertEqual(try signedByte.evaluate("-7 % 3", radix: 10).bits, 255)
    }

    func testLogicShiftsRotationsAndByteSwap() throws {
        let cases: [(String, UInt64)] = [
            ("0OR1", 1), ("0XOR1", 1), ("0XNOR1", 0xFE),
            ("F0ANDCC", 0xC0), ("F0 or CC", 0xFC), ("F0 XOR CC", 0x3C), ("Not 0F", 0xF0),
            ("F0 NAND CC", 0x3F), ("F0 NOR CC", 3), ("F0 XNOR CC", 0xC3), ("~(F0 | CC)", 3),
            ("81 >> 1", 0xC0), ("81 >>> 1", 0x40), ("81 << 1", 2), ("rol(81)", 3),
            ("ror(81)", 0xC0), ("ROR(80)", 0x40), ("swap(81)", 0x81)
        ]
        for word in [byte, signedByte] {
            for (expression, expected) in cases {
                XCTAssertEqual(try word.evaluate(expression, radix: 16).bits, expected, expression)
            }
        }
        let word = RadixInteger(width: 32, signed: false)
        XCTAssertEqual(try word.evaluate("SWAP(0x12_34_56_78)", radix: 10).bits, 0x78563412)
    }

    func testShiftCountsAreCheckedBeforeWrappingAndWithoutResettingEarlierOverflow() throws {
        for word in [byte, signedByte] {
            for invalid in ["1 << -255", "1 >>> (1 - 2)", "ROR(1, -255)", "ROL(1, 8)", "1 << (127 + 127 + 3)"] {
                XCTAssertThrowsError(try word.evaluate(invalid, radix: 10), invalid)
            }
            XCTAssertEqual(try word.evaluate("ROL(0x81, 1 + 2)", radix: 10), .init(bits: 0x0C, overflow: false))
            XCTAssertEqual(try word.evaluate("ROR(0x81, 3)", radix: 10), .init(bits: 0x30, overflow: false))
            XCTAssertEqual(try word.evaluate("ROR(ROL(255, 0), 0)", radix: 10).bits, 0xFF)
        }
        XCTAssertThrowsError(try byte.evaluate("1 >>> (1 - 255)", radix: 10))
        XCTAssertEqual(try byte.evaluate("(255 + 2) << 1", radix: 10), .init(bits: 2, overflow: true))
        XCTAssertEqual(try signedByte.evaluate("-0x80", radix: 10), .init(bits: 128, overflow: false))
        XCTAssertEqual(try signedByte.evaluate("-0b1000_0000", radix: 10), .init(bits: 128, overflow: false))
        XCTAssertThrowsError(try signedByte.evaluate("-0x81", radix: 10))
        let word = RadixInteger(width: 64, signed: false)
        XCTAssertEqual(try word.evaluate("ROR(1, 0)", radix: 10).bits, 1)
        XCTAssertEqual(try word.evaluate("ROL(1, 63)", radix: 10).bits, 1 << 63)
    }

    func testBadInputAndUnboundedNestingProduceLocalizedErrors() {
        let invalid = ["", "(1+2", "1)", "1+", "()", "0x", "0b2", "0o8", "10A", "0x100", "-129",
                       "_0", "2_", "1__2", "1 / 0", "1 MOD 0", "1 << -1", "1 >> 8", "1 >>> 255", "1.2", "@",
                       String(repeating: "~", count: 100) + "1", String(repeating: "0", count: 4097)]
        for text in invalid {
            XCTAssertThrowsError(try signedByte.evaluate(text, radix: 10), text) { error in
                XCTAssertTrue(error.localizedDescription.contains("。"))
            }
        }
        XCTAssertThrowsError(try byte.evaluate("1 << -1", radix: 10))
        XCTAssertThrowsError(try byte.evaluate("2", radix: 2))
    }
}
