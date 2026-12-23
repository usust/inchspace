import XCTest
@testable import inchspace

@MainActor
final class ToolboxDelimitedTextTests: XCTestCase {
    func testCSVRetainsHeaderOrderEmptyValuesAndExactStrings() throws {
        let source = "\u{FEFF}\"z,name\",a, 空值 ,数字,布尔\r\n\"寸,\"\"空间\"\"\",  00123 ,,123456789012345678901,true\r\n"
        let output = try ToolboxDelimitedText.convert(source, format: .csv, firstRowAsKeys: true)
        XCTAssertEqual(output.rowCount, 1)
        XCTAssertEqual(output.columnCount, 5)
        let objects = try JSONDecoder().decode([[String: String]].self, from: Data(output.json.utf8))
        XCTAssertEqual(objects, [["z,name": "寸,\"空间\"", "a": "  00123 ", " 空值 ": "", "数字": "123456789012345678901", "布尔": "true"]])
        let first = try XCTUnwrap(output.json.range(of: "\"z,name\""))
        let second = try XCTUnwrap(output.json.range(of: "\"a\""))
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
    }

    func testTSVMatrixPreservesFirstRowQuotedTabsAndMixedLineEndings() throws {
        let source = "\u{FEFF}A\tA\t\r\n\"a\tb\"\t\"1\r\n2\r3\n4\"\t\"\"\r1,2\t\t\n\t🌙\t"
        let output = try ToolboxDelimitedText.convert(source, format: .tsv, firstRowAsKeys: false)
        XCTAssertEqual(output.rowCount, 4)
        XCTAssertEqual(output.columnCount, 3)
        let rows = try JSONDecoder().decode([[String]].self, from: Data(output.json.utf8))
        XCTAssertEqual(rows, [["A", "A", ""], ["a\tb", "1\r\n2\r3\n4", ""], ["1,2", "", ""], ["", "🌙", ""]])
    }

    func testEscapingAppliesToKeysAndValuesAndOnlyLeadingBOMIsRemoved() throws {
        let source = "\"a\"\"b\",c\\d\n\"\"\"\\\t\u{1}\",\u{FEFF}null\n,"
        let output = try ToolboxDelimitedText.convert(source, format: .csv, firstRowAsKeys: true)
        let rows = try JSONDecoder().decode([[String: String]].self, from: Data(output.json.utf8))
        XCTAssertEqual(rows, [["a\"b": "\"\\\t\u{1}", "c\\d": "\u{FEFF}null"], ["a\"b": "", "c\\d": ""]])
    }

    func testHeaderOnlyAndBlankRecordsDoNotInventTrailingRows() throws {
        for ending in ["", "\r", "\n", "\r\n"] {
            let header = try ToolboxDelimitedText.convert("name,value" + ending, format: .csv, firstRowAsKeys: true)
            XCTAssertEqual(header.json, "[]")
            XCTAssertEqual(header.columnCount, 2)
            XCTAssertEqual(header.rowCount, 0)
            let table = try ToolboxDelimitedText.convert("A\r\n\r\nB" + ending, format: .csv, firstRowAsKeys: false)
            let rows = try JSONDecoder().decode([[String]].self, from: Data(table.json.utf8))
            XCTAssertEqual(rows, [["A"], [""], ["B"]])
        }
        for input in ["", "\u{FEFF}"] {
            XCTAssertThrowsError(try ToolboxDelimitedText.convert(input, format: .csv, firstRowAsKeys: false))
        }
    }

    func testMalformedTableReportsPhysicalLineAndFieldNumber() {
        for (source, line, column, reason) in [
            ("a, \t\n1,2", 1, 2, "字段名为空"),
            ("a,\"a\"\n1,2", 1, 2, "字段名重复"),
            ("a,b\r\n1", 2, 2, "缺少字段"),
            ("a,b\n1,2,", 2, 3, "超出首行"),
            ("a,b\n1,un\"quoted", 2, 2, "意外的双引号"),
            ("a,b\n1,\"x\"x", 2, 2, "多余字符"),
            ("a,b\n1,\"x\ny", 2, 2, "未闭合"),
            ("a,b\r\n\"x\r\ny\",1\r2,\"broken", 4, 2, "未闭合")
        ] {
            XCTAssertThrowsError(try ToolboxDelimitedText.convert(source, format: .csv, firstRowAsKeys: true)) { error in
                XCTAssertTrue(error.localizedDescription.contains("第 \(line) 行第 \(column) 列"), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains("请"))
            }
        }
        XCTAssertThrowsError(try ToolboxDelimitedText.convert("1\t2\n3", format: .tsv, firstRowAsKeys: false))
    }

    func testSizeLimitsIncludeEmptyCellsAndRepeatedHeaderBytes() {
        let inputs = [
            (String(repeating: "🌙", count: DeveloperToolbox.inputLimit / 4 + 1), false, "2 MiB"),
            (String(repeating: ",", count: ToolboxDelimitedText.cellLimit), false, "单元格"),
            (String(repeating: "列", count: 100_000) + String(repeating: "\nx", count: 60_000), true, "16 MiB")
        ]
        for (input, header, limit) in inputs {
            XCTAssertThrowsError(try ToolboxDelimitedText.convert(input, format: .csv, firstRowAsKeys: header)) { error in
                XCTAssertTrue(error.localizedDescription.contains(limit), error.localizedDescription)
            }
        }
    }

    func testCancellationStopsConversion() async {
        let work = Task { try ToolboxDelimitedText.convert("a,b\n1,2", format: .csv, firstRowAsKeys: true) }
        work.cancel()
        do {
            _ = try await work.value
            XCTFail("Cancelled conversion returned a result")
        } catch { XCTAssertTrue(error is CancellationError) }
    }
}
