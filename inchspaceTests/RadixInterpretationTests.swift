import XCTest
@testable import inchspace

@MainActor
final class RadixInterpretationTests: XCTestCase {
    func testBinaryOneHasConcurrentIntegerAndFloatReadings() throws {
        let result = try RadixInterpretation("00111111 10000000 00000000 00000000")
        XCTAssertEqual(result.radix, 2)
        XCTAssertEqual(result.width, 32)
        XCTAssertEqual(result.padding, 0)
        XCTAssertEqual(result.bytes, "3F 80 00 00")
        XCTAssertEqual(result.value("Int32"), "1065353216")
        XCTAssertEqual(result.value("UInt32"), "1065353216")
        XCTAssertEqual(result.value("Float32"), "1.0")
        XCTAssertTrue(result.hint.contains("Float32"))
    }

    func testRadixCanBeInferredOrSpecifiedForAmbiguousDigits() throws {
        let automatic = try RadixInterpretation("0101")
        XCTAssertEqual(automatic.bits, 5)
        XCTAssertEqual(automatic.padding, 4)
        let hex = try RadixInterpretation("0101", radix: 16)
        XCTAssertEqual(hex.width, 16)
        XCTAssertEqual(hex.bits, 257)
        XCTAssertEqual(try RadixInterpretation("0X0101").bits, hex.bits)
        XCTAssertEqual(try RadixInterpretation("  0B01_01\n").bits, automatic.bits)
        XCTAssertEqual(try RadixInterpretation("0B 01", radix: 16).bits, 0x0B01)
        XCTAssertEqual(try RadixInterpretation("0b000000001").width, 16)
        XCTAssertEqual(try RadixInterpretation("0x0000_0000_0000_0001").width, 64)
    }

    func testByteOrderAppliesInsideSelectedWidthAfterPadding() throws {
        let single = try RadixInterpretation("00 00 80 3f", littleEndian: true)
        XCTAssertEqual(single.bytes, "3F 80 00 00")
        XCTAssertEqual(single.value("Float32"), "1.0")
        XCTAssertEqual(try RadixInterpretation("FF", width: 16, littleEndian: true).bytes, "FF 00")
        XCTAssertEqual(try RadixInterpretation("AB CD EF").bytes, "00 AB CD EF")
        XCTAssertEqual(try RadixInterpretation("69 48", littleEndian: true).value("ASCII"), "Hi")
    }

    func testIntegersAreSignExtendedExactlyAtEachWidth() throws {
        for width in [8, 16, 32, 64] {
            let ones = try RadixInterpretation(String(repeating: "1", count: width))
            XCTAssertEqual(ones.value("Int\(width)"), "-1")
            XCTAssertEqual(ones.value("UInt\(width)"), String(UInt64.max >> (64 - width)))
            let minimum = try RadixInterpretation("1" + String(repeating: "0", count: width - 1))
            XCTAssertEqual(minimum.value("Int\(width)"), String(Int64.min >> (64 - width)))
            if width == 8 {
                XCTAssertNil(minimum.floatingPoint)
            } else {
                XCTAssertEqual(minimum.value("Float\(width)"), "-0.0")
                XCTAssertTrue(minimum.hint.contains("负零"))
            }
        }
        XCTAssertTrue(try RadixInterpretation("0x00000003").hint.contains("小整数"))
        XCTAssertTrue(try RadixInterpretation("0x7FC00000").hint.contains("NaN"))
    }

    func testTextUsesOriginalBytesAndUnicodeUsesWholeNumber() throws {
        let ascii = try RadixInterpretation("0x4869")
        XCTAssertEqual(ascii.value("ASCII"), "Hi")
        XCTAssertTrue(ascii.hint.contains("ASCII"))
        let utf8 = try RadixInterpretation("E4 B8 AD")
        XCTAssertEqual(utf8.padding, 8)
        XCTAssertEqual(utf8.value("UTF-8"), "中")
        XCTAssertNil(utf8.value("Unicode"))
        XCTAssertNil(try RadixInterpretation("00 E4 B8 AD").value("UTF-8"))
        XCTAssertEqual(try RadixInterpretation("0x4E2D").value("Unicode"), "中")
        XCTAssertEqual(try RadixInterpretation("0x1F600").value("Unicode"), "😀")
        XCTAssertNil(try RadixInterpretation("0xD800").value("Unicode"))
        XCTAssertNil(try RadixInterpretation("E2 80 AE").value("UTF-8"))
        XCTAssertNil(try RadixInterpretation("FF FF").value("UTF-8"))
    }

    func testInvalidDataIsRejectedWithoutTruncation() {
        for input in ["", "_  ", "_1", "1__2", "FF_", "0b", "0x", "0b102", "0xQ", "-1", "+01", "1.0", "0x00000000000000000",
                      String(repeating: "0", count: 65), String(repeating: "_", count: 2048) + "1"] {
            XCTAssertThrowsError(try RadixInterpretation(input), input)
        }
        XCTAssertThrowsError(try RadixInterpretation("000000000", width: 8))
        XCTAssertThrowsError(try RadixInterpretation("0x10", radix: 2))
        XCTAssertThrowsError(try RadixInterpretation("2", radix: 2))
        XCTAssertThrowsError(try RadixInterpretation("1", radix: 10))
        XCTAssertThrowsError(try RadixInterpretation("1", width: 128))
    }
}

private extension RadixInterpretation {
    func value(_ title: String) -> String? { candidates.first { $0.title == title }?.value }
}
