import XCTest
@testable import inchspace

final class RadixFractionTests: XCTestCase {
    func testDecimalAndBinaryFractionsRoundTripExactly() throws {
        let input = try RadixFraction(" -0010.62500 ", radix: 10, precision: 16)
        XCTAssertEqual(input.decimal, "-10.625")
        XCTAssertEqual(input.binary, "-1010.101")
        XCTAssertEqual(input.hexadecimal, "-0xA.A")
        XCTAssertTrue(input.exact)
        XCTAssertEqual(input.floats.map(\.bits), [0xC950, 0xC12A0000, 0xC025400000000000])
        XCTAssertTrue(input.floats.allSatisfy { $0.rounding == nil })
        let binary = try RadixFraction("−0b10_10.1010 0000", radix: 2, precision: 16)
        XCTAssertEqual(binary.decimal, input.decimal)
        XCTAssertEqual(binary.binary, input.binary)
        XCTAssertEqual(binary.hexadecimal, "-0xA.A")
        XCTAssertEqual(try RadixFraction("+.625", radix: 10, precision: 3).binary, "0.101")
        XCTAssertEqual(try RadixFraction("101.", radix: 2, precision: 16).decimal, "5")
    }

    func testOrdinaryHexadecimalUsesVisibleBinaryAndKeepsZeroShape() throws {
        XCTAssertEqual(try RadixFraction("111.125", radix: 10, precision: 16).hexadecimal, "0x6F.2")
        XCTAssertEqual(try RadixFraction("10.625", radix: 10, precision: 16).hexadecimal, "0xA.A")
        XCTAssertEqual(try RadixFraction("0.625", radix: 10, precision: 16).hexadecimal, "0x0.A")
        XCTAssertEqual(try RadixFraction("-0.0", radix: 10, precision: 16).hexadecimal, "-0x0")
        XCTAssertEqual(try RadixFraction("0000.101", radix: 2, precision: 16).hexadecimal, "0x0.A")
        XCTAssertEqual(try RadixFraction("00001111.0001", radix: 2, precision: 16).hexadecimal, "0xF.1")
    }

    func testOrdinaryHexadecimalKeepsVisibleTruncationWithoutChangingExactState() throws {
        let tenth = try RadixFraction("0.1", radix: 10, precision: 16)
        XCTAssertEqual(tenth.binary, "0.0001100110011001")
        XCTAssertEqual(tenth.hexadecimal, "0x0.1999")
        XCTAssertFalse(tenth.exact)

        let short = try RadixFraction("0.1", radix: 10, precision: 5)
        XCTAssertEqual(short.binary, "0.00011")
        XCTAssertEqual(short.hexadecimal, "0x0.18")
        XCTAssertFalse(short.exact)

        let truncated = try RadixFraction("0.625", radix: 10, precision: 1)
        XCTAssertEqual(truncated.binary, "0.1")
        XCTAssertEqual(truncated.hexadecimal, "0x0.8")
        XCTAssertFalse(truncated.exact)

        let exact = try RadixFraction("0.5", radix: 10, precision: 1)
        XCTAssertEqual(exact.binary, "0.1")
        XCTAssertEqual(exact.hexadecimal, "0x0.8")
        XCTAssertTrue(exact.exact)
    }

    func testVisibleTruncationDoesNotChangeIEEEEncoding() throws {
        let tenth = try RadixFraction("0.1", radix: 10, precision: 16)
        XCTAssertEqual(tenth.binary, "0.0001100110011001")
        XCTAssertFalse(tenth.exact)
        XCTAssertTrue(tenth.floats.allSatisfy { $0.rounding != nil })
        XCTAssertEqual(tenth.floats.map(\.bits), [0x2E66, 0x3DCCCCCD, 0x3FB999999999999A])
        XCTAssertEqual(tenth.floats[1].exactValue, "0.100000001490116119384765625")
        let extended = try RadixFraction("0.1", radix: 10, precision: 128)
        XCTAssertFalse(extended.exact)
        XCTAssertEqual(extended.binary.count, 130)
        XCTAssertEqual(extended.floats.map(\.bits), tenth.floats.map(\.bits))
        let short = try RadixFraction("0.125", radix: 10, precision: 2)
        XCTAssertEqual(short.binary, "0.00")
        XCTAssertFalse(short.exact)
        XCTAssertTrue(short.floats.allSatisfy { $0.rounding == nil })
    }

    func testExactDigitsBeyondDoublePrecisionAndHalfwayCases() throws {
        let large = try RadixFraction("18446744073709551615.5", radix: 10, precision: 16)
        XCTAssertEqual(large.binary, String(repeating: "1", count: 64) + ".1")
        XCTAssertEqual(try RadixFraction(large.binary, radix: 2, precision: 16).decimal, large.decimal)
        XCTAssertTrue(large.exact)
        XCTAssertNotNil(large.floats[2].rounding)

        // Just above a representable midpoint. Rounding to Double first would erase the last digit.
        let half = try RadixFraction("1.000488281250000000001", radix: 10, precision: 16)
        let single = try RadixFraction("1.00000005960464477539062500001", radix: 10, precision: 16)
        XCTAssertEqual(half.floats[0].bits, 0x3C01)
        XCTAssertEqual(single.floats[1].bits, 0x3F800001)
        let tie = try RadixFraction("1.00048828125", radix: 10, precision: 16)
        XCTAssertEqual(tie.floats[0].bits, 0x3C00)
    }

    func testNegativeZeroAndFloatFields() throws {
        let zero = try RadixFraction("-0.0", radix: 10, precision: 16)
        XCTAssertEqual(zero.binary, "-0")
        XCTAssertEqual(zero.floats.map(\.bits), [0x8000, 0x80000000, 0x8000000000000000])
        XCTAssertTrue(zero.floats.allSatisfy { $0.value == "-0.0" && $0.classification == "负零" && $0.rounding == nil })
        let one = RadixFloat(bits: 0x3F800000, width: 32)
        XCTAssertEqual(one.sign, "0")
        XCTAssertEqual(one.exponent, "01111111")
        XCTAssertEqual(one.fraction, String(repeating: "0", count: 23))
        XCTAssertEqual(one.value, "1.0")
        let nan = RadixFloat(bits: 0xFF800001, width: 32)
        XCTAssertEqual(nan.value, "NaN")
        XCTAssertEqual(nan.bits, 0xFF800001)
        XCTAssertEqual(RadixFloat(bits: 0xFC00, width: 16).value, "-∞")
    }

    func testSubnormalUnderflowAndOverflow() throws {
        let small = try RadixFraction("0." + String(repeating: "0", count: 1073) + "1", radix: 2, precision: 16)
        XCTAssertTrue(small.exact)
        XCTAssertEqual(small.floats[2].classification, "次正规数")
        XCTAssertEqual(small.floats[2].bits, 1)
        XCTAssertEqual(small.floats[2].exactValue, small.decimal)
        XCTAssertNil(small.floats[2].rounding)
        XCTAssertEqual(small.floats[1].rounding, "下溢至零")
        let large = try RadixFraction("65536", radix: 10, precision: 16)
        XCTAssertEqual(large.floats[0].value, "+∞")
        XCTAssertEqual(large.floats[0].rounding, "上溢至无穷")
        XCTAssertNil(large.floats[1].rounding)
    }

    func testDecimalExpansionAtBinary64Extremes() {
        let tiny = RadixFloat(bits: Double.leastNonzeroMagnitude.bitPattern, width: 64)
        XCTAssertEqual(tiny.exactValue.count, 1076)
        XCTAssertTrue(tiny.exactValue.hasPrefix("0."))
        XCTAssertTrue(tiny.exactValue.hasSuffix("06419718265533447265625"))
        XCTAssertEqual(Double(tiny.exactValue), .leastNonzeroMagnitude)
        let maximum = RadixFloat(bits: Double.greatestFiniteMagnitude.bitPattern, width: 64)
        XCTAssertEqual(maximum.exactValue.count, 309)
        XCTAssertTrue(maximum.exactValue.hasSuffix("81250404026184124858368"))
        XCTAssertEqual(Double(maximum.exactValue), .greatestFiniteMagnitude)
    }

    func testHalfPrecisionBoundariesAndTies() throws {
        let midpoint = "0." + String(repeating: "0", count: 24) + "1"
        let atTie = try RadixFraction(midpoint, radix: 2, precision: 16).floats[0]
        XCTAssertEqual(atTie.bits, 0)
        XCTAssertEqual(atTie.rounding, "下溢至零")
        let aboveTie = try RadixFraction(midpoint + "0001", radix: 2, precision: 16).floats[0]
        XCTAssertEqual(aboveTie.bits, 1)
        XCTAssertEqual(aboveTie.exactValue, "0.000000059604644775390625")
        XCTAssertEqual(aboveTie.classification, "次正规数")
        XCTAssertEqual(try RadixFraction("65519.99", radix: 10, precision: 16).floats[0].bits, 0x7BFF)
        XCTAssertEqual(try RadixFraction("65520", radix: 10, precision: 16).floats[0].bits, 0x7C00)
    }

    func testRejectsMalformedUnsupportedAndOversizedInput() {
        for text in ["", ".", "-", "1.2.3", "0xA", "1__2", "_12", "1._0", "1_", "1-2", "NaN", "inf", "1e3"] {
            XCTAssertThrowsError(try RadixFraction(text, radix: 10, precision: 16), text)
        }
        for text in ["0b", "0.12", "--0.1", "0b 1", "0x10", String(repeating: "1", count: 1101)] {
            XCTAssertThrowsError(try RadixFraction(text, radix: 2, precision: 16), text)
        }
        XCTAssertThrowsError(try RadixFraction("0", radix: 8, precision: 16))
        XCTAssertThrowsError(try RadixFraction("0", radix: 10, precision: 0))
        XCTAssertThrowsError(try RadixFraction("0", radix: 10, precision: Int.max))
    }
}
