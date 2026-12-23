import XCTest
@testable import inchspace

@MainActor
final class DirectoryComparisonLabelsTests: XCTestCase {
    func testExactBytesAndNanosecondDifferencesAreVisible() {
        func description(_ fraction: Int) -> String {
            DirectoryComparisonLabels.description(.file(bytes: .max, seconds: 1_700_000_000, nanoseconds: fraction))
        }
        XCTAssertEqual(description(1), "9223372036854775807 字节 · 2023-11-14 22:13:20.000000001 UTC")
        XCTAssertNotEqual(description(1), description(2))
        XCTAssertEqual(DirectoryComparisonLabels.description(.file(bytes: 0, seconds: -1, nanoseconds: 999_999_999)),
                       "0 字节 · 1969-12-31 23:59:59.999999999 UTC")
        XCTAssertEqual(DirectoryComparisonLabels.description(.file(bytes: 1, seconds: .max, nanoseconds: 0)),
                       "1 字节 · Unix 时间 9223372036854775807 秒 + 0 纳秒")
    }

    func testSkippedReasonIsDistinctFromMissingOrEmptyDirectory() {
        XCTAssertEqual(DirectoryComparisonLabels.description(nil), "无此项")
        XCTAssertEqual(DirectoryComparisonLabels.description(.directory), "目录")
        XCTAssertEqual(DirectoryComparisonLabels.description(.skipped("未下载的占位项")), "未比较 · 未下载的占位项")
    }
}
