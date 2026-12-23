import Foundation
import XCTest
@testable import inchspace

nonisolated final class TransferEstimateCalculatorTests: XCTestCase {
    private typealias Calculator = TransferEstimateCalculator

    private func duration(_ size: String, _ unit: Calculator.SizeUnit = .b, speed: String = "1",
                          in speedUnit: Calculator.SpeedUnit = .mbps) throws -> Calculator.Result {
        try Calculator.calculate(mode: .duration, size: size, sizeUnit: unit, speed: speed, speedUnit: speedUnit)
    }

    private func rate(_ size: String = "1", _ unit: Calculator.SizeUnit = .b, hours: String = "",
                      minutes: String = "", seconds: String = "", in target: Calculator.SpeedUnit = .mbps) throws -> Calculator.Result {
        try Calculator.calculate(mode: .rate, size: size, sizeUnit: unit, speed: "", speedUnit: .mbps,
                                 hours: hours, minutes: minutes, seconds: seconds, targetUnit: target)
    }

    private func reject(_ failure: Calculator.Failure, _ result: @autoclosure () throws -> Calculator.Result,
                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try result(), file: file, line: line) { error in
            XCTAssertEqual(error as? Calculator.Failure, failure, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("private"), file: file, line: line)
        }
    }

    func testDecimalAndBinarySizeUnitsRepresentExactBytes() throws {
        let values: [Calculator.SizeUnit: UInt128] = [
            .b: 1, .kb: 1_000, .mb: 1_000_000, .gb: 1_000_000_000, .tb: 1_000_000_000_000,
            .kib: 1_024, .mib: 1_048_576, .gib: 1_073_741_824, .tib: 1_099_511_627_776
        ]
        for unit in Calculator.SizeUnit.allCases {
            XCTAssertEqual(try duration("1", unit).bytes, values[unit])
        }
        XCTAssertEqual(try duration("0000.001", .kb).bytes, 1)
        XCTAssertEqual(try duration("0.000001", .mb).bytes, 1)
        XCTAssertEqual(try duration("0.015625", .kib).bytes, 16)
        XCTAssertEqual(try duration("1.250000", .gib).bytes, 1_342_177_280)
        XCTAssertEqual(try duration("003.000", .b).bytes, 3)
        reject(.notWholeBytes, try duration("0.1"))
        reject(.notWholeBytes, try duration("1.001", .kib))
        reject(.notWholeBytes, try rate("0.000001", .kb, seconds: "1"))
    }

    func testEffectiveSpeedAndWholeSecondRounding() throws {
        XCTAssertEqual(try duration("1", speed: "0.000001").durationSeconds, 8)
        XCTAssertEqual(try duration("1", speed: "0.000003").durationSeconds, 3)
        XCTAssertEqual(try duration("1", .gb, speed: "1", in: .gbps).durationSeconds, 8)
        XCTAssertEqual(try duration("1", .mb, speed: "1", in: .megabytesPerSecond).durationSeconds, 1)
        XCTAssertEqual(try duration("1", .mib, speed: "1", in: .megabytesPerSecond).durationSeconds, 2)
        XCTAssertEqual(try duration("1", .mib, speed: "1", in: .mebibytesPerSecond).durationSeconds, 1)
        XCTAssertEqual(try duration("1", .mib, speed: "0.999999", in: .mebibytesPerSecond).durationSeconds, 2)
        XCTAssertEqual(try duration("1", .mib, speed: "1.000001", in: .mebibytesPerSecond).durationSeconds, 1)
        XCTAssertEqual(try duration("1", .mib, speed: "0.000001", in: .mebibytesPerSecond).durationSeconds, 1_000_000)
        let result = try duration("3661", .mb, speed: "8")
        XCTAssertEqual(result.durationText, "1 小时 1 分 1 秒")
        XCTAssertNil(result.requiredBitsPerSecond)
        XCTAssertNil(result.requiredBitsText)
        XCTAssertNil(result.targetRateMilliUnits)
        XCTAssertNil(result.targetRateText)
        XCTAssertNil(result.targetUnit)
    }

    func testRequiredRateUsesExactFractionForEachUnitWithoutDoubleRounding() throws {
        let mib = try rate("1", .mib, minutes: "16", seconds: "40", in: .mebibytesPerSecond)
        XCTAssertEqual(mib.durationSeconds, 1_000)
        XCTAssertEqual(mib.durationText, "0 小时 16 分 40 秒")
        XCTAssertEqual(mib.requiredBitsPerSecond, 8_389)
        XCTAssertEqual(mib.requiredBitsText, "8389 bit/s")
        XCTAssertEqual(mib.targetRateMilliUnits, 1)
        XCTAssertEqual(mib.targetRateText, "0.001 MiB/s")
        XCTAssertEqual(try rate("1048577", minutes: "16", seconds: "40", in: .mebibytesPerSecond).targetRateText, "0.002 MiB/s")
        XCTAssertEqual(try rate("1", .mb, seconds: "1").targetRateText, "8.000 Mbps")
        XCTAssertEqual(try rate("1", .gb, seconds: "3", in: .gbps).targetRateText, "2.667 Gbps")
        XCTAssertEqual(try rate("1", .mb, seconds: "3", in: .megabytesPerSecond).targetRateText, "0.334 MB/s")
        let small = try rate(seconds: "9")
        XCTAssertEqual(small.requiredBitsPerSecond, 1)
        XCTAssertEqual(small.targetRateText, "0.001 Mbps")
    }

    func testEveryPublishedRateMeetsItsDeadlineAndIsTheSmallestThreeDecimalValue() throws {
        let factors: [Calculator.SpeedUnit: UInt128] = [
            .mbps: 1_000_000, .gbps: 1_000_000_000, .megabytesPerSecond: 8_000_000, .mebibytesPerSecond: 8_388_608
        ]
        for (unit, factor) in factors {
            for bytes in ["1", "125", "999", "125000", "1048576", "1048577", "12345678901", "987654321000"] {
                for seconds in ["1", "2", "7", "13", "59"] {
                    let result = try rate(bytes, seconds: seconds, in: unit)
                    let milli = try XCTUnwrap(result.targetRateMilliUnits)
                    let whole = try XCTUnwrap(result.requiredBitsPerSecond)
                    let interval = result.durationSeconds
                    let bits = result.bytes * 8
                    XCTAssertGreaterThanOrEqual(whole * interval, bits)
                    XCTAssertLessThan((whole - 1) * interval, bits)
                    XCTAssertGreaterThanOrEqual(milli * factor * interval, bits * 1_000)
                    XCTAssertLessThan((milli - 1) * factor * interval, bits * 1_000)
                    let displayed = try XCTUnwrap(result.targetRateText?.split(separator: " ").first)
                    let estimate = try duration(bytes, speed: String(displayed), in: unit)
                    XCTAssertLessThanOrEqual(estimate.durationSeconds, interval)
                }
            }
        }
    }

    func testClockComponentsAreOptionalBoundedIntegersWithPositiveTotal() throws {
        let full = try rate(hours: "999999", minutes: "59", seconds: "59")
        XCTAssertEqual(full.durationSeconds, 3_599_999_999)
        XCTAssertEqual(full.durationText, "999999 小时 59 分 59 秒")
        XCTAssertEqual(try rate(hours: "01").durationSeconds, 3_600)
        XCTAssertEqual(try rate(minutes: "1").durationSeconds, 60)
        XCTAssertEqual(try rate(seconds: "0001").durationSeconds, 1)
        reject(.zeroDuration, try rate())
        reject(.zeroDuration, try rate(hours: "0", minutes: "00", seconds: "000"))
        reject(.invalidMinute, try rate(minutes: "60"))
        reject(.invalidSecond, try rate(seconds: "60"))
        reject(.outOfRange(.hours), try rate(hours: "1000000"))
        for invalid in ["1.0", " 9", "3 ", "-2", "+5", "岁", "０", "private", "1\n"] {
            reject(.invalid(.hours), try rate(hours: invalid))
            reject(.invalid(.minutes), try rate(minutes: invalid))
            reject(.invalid(.seconds), try rate(seconds: invalid))
        }
    }

    func testASCIIAndSixDecimalGrammarRejectsAmbiguousInput() {
        for invalid in ["", ".", ".1", "1.", "1.2.3", "-5", "+5", " 1", "1 ", "1_000", "1,000", "1e0", "NaN", "inf",
                        "１", "١", "1\r", "1\t", "1\n", "\u{FEFF}1", "1\u{0}", "private"] {
            reject(.invalid(.size), try duration(invalid))
            reject(.invalid(.speed), try duration("1", speed: invalid))
        }
        for zero in ["0", "000", "0.0", "00.000000"] {
            reject(.nonPositive(.size), try duration(zero))
            reject(.nonPositive(.speed), try duration("1", speed: zero))
        }
        reject(.tooManyDecimals(.size), try duration("1.0000000", .gb))
        reject(.tooManyDecimals(.speed), try duration("1", speed: "0.0000001"))
    }

    func testEveryInputHasAByteLimitAndOverflowCannotTrap() throws {
        XCTAssertEqual(Calculator.inputByteLimit, 256)
        let exact = String(repeating: "0", count: 255) + "1"
        XCTAssertEqual(try duration(exact, speed: exact).bytes, 1)
        XCTAssertEqual(try rate(hours: exact, minutes: exact, seconds: exact).durationSeconds, 3_661)
        for invalid in ["0" + exact, String(repeating: "9", count: 256)] {
            reject(.outOfRange(.size), try duration(invalid))
            reject(.outOfRange(.speed), try duration("1", speed: invalid))
            reject(.outOfRange(.hours), try rate(hours: invalid))
            reject(.outOfRange(.minutes), try rate(minutes: invalid))
            reject(.outOfRange(.seconds), try rate(seconds: invalid))
        }
        reject(.outOfRange(.size), try duration(String(UInt128.max), .tib))
        reject(.outOfRange(.speed), try duration("1", speed: String(UInt128.max), in: .gbps))
    }

    func testIntegerExtremesDoNotUseFloatingPointOrTruncateLargeOutputs() throws {
        let maxBytes = String(Int64.max)
        let exactBits: UInt128 = 73_786_976_294_838_206_456
        let slow = try duration(maxBytes, speed: "0.000001")
        XCTAssertEqual(slow.bytes, UInt128(Int64.max))
        XCTAssertEqual(slow.durationSeconds, exactBits)
        XCTAssertEqual(try duration("9223372036854775807.000000").bytes, UInt128(Int64.max))
        let fast = try rate(maxBytes, seconds: "1")
        XCTAssertEqual(fast.requiredBitsPerSecond, exactBits)
        XCTAssertEqual(fast.targetRateText, "73786976294838.207 Mbps")
        reject(.outOfRange(.size), try duration("9223372036854775808"))
        XCTAssertEqual(try duration("1", speed: "1000000", in: .gbps).durationSeconds, 1)
        XCTAssertEqual(try duration("1", speed: "125000000", in: .megabytesPerSecond).durationSeconds, 1)
        reject(.outOfRange(.speed), try duration("1", speed: "1000000.000001", in: .gbps))
        reject(.outOfRange(.speed), try duration("1", speed: "125000000.000001", in: .megabytesPerSecond))
    }

    func testOnlyActiveInputsAreValidatedOrIncludedInTheSummary() throws {
        let estimate = try Calculator.calculate(mode: .duration, size: "1.5", sizeUnit: .gb, speed: "8", speedUnit: .mbps,
                                                hours: "private", minutes: "60", seconds: "-1", targetUnit: .gbps)
        XCTAssertTrue(estimate.summary.contains("1.5 GB"))
        XCTAssertTrue(estimate.summary.contains("8 Mbps"))
        XCTAssertTrue(estimate.summary.contains("1500 秒"))
        XCTAssertFalse(estimate.summary.contains("private"))
        let target = try Calculator.calculate(mode: .rate, size: "1", sizeUnit: .mib, speed: "private", speedUnit: .gbps,
                                              minutes: "16", seconds: "40", targetUnit: .mebibytesPerSecond)
        for text in ["1 MiB", "1000 秒", "0.001 MiB/s", "8389 bit/s", "向上取整", "恒定有效速率"] {
            XCTAssertTrue(target.summary.contains(text))
        }
        XCTAssertFalse(target.summary.contains("private"))
        XCTAssertFalse(target.summary.contains("Gbps"))
    }
}
