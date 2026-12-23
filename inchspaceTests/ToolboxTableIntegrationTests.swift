import XCTest
@testable import inchspace

@MainActor
final class ToolboxTableIntegrationTests: XCTestCase {
    func testPreviewBoundsCombiningMarksAndNeverCutsThroughUTF8Scalar() {
        let text = "a" + String(repeating: "\u{301}", count: 100_000)
        let preview = DeveloperToolbox.preview(text)
        XCTAssertTrue(preview.truncated)
        XCTAssertLessThanOrEqual(preview.text.utf8.count, DeveloperToolbox.previewLimit)
        XCTAssertFalse(preview.text.contains("�"))
        XCTAssertTrue(text.utf8.starts(with: preview.text.utf8))
        let short = String(repeating: "🌙", count: DeveloperToolbox.previewLimit / 4)
        XCTAssertFalse(DeveloperToolbox.preview(short).truncated)
        XCTAssertEqual(DeveloperToolbox.preview(short + "🌙").text, short)
    }

    func testTableOptionsInvalidateResultsAndPreserveRawValues() async throws {
        let model = DeveloperToolbox()
        model.mode = .table
        model.input = "id\t名称\n0001\t寸空间\n"
        await model.convertTable().value
        XCTAssertEqual(model.tableSize?.columns, 1)
        model.tableFormat = .tsv
        XCTAssertNil(model.tableSize)
        XCTAssertTrue(model.result.isEmpty)
        await model.convertTable().value
        XCTAssertEqual(model.tableSize?.rows, 1)
        XCTAssertEqual(model.tableSize?.columns, 2)
        let objects = try JSONDecoder().decode([[String: String]].self, from: Data(model.result.utf8))
        XCTAssertEqual(objects, [["id": "0001", "名称": "寸空间"]])

        model.firstRowAsKeys = false
        XCTAssertTrue(model.result.isEmpty)
        XCTAssertNil(model.tableSize)
        await model.convertTable().value
        let matrix = try JSONDecoder().decode([[String]].self, from: Data(model.result.utf8))
        XCTAssertEqual(matrix, [["id", "名称"], ["0001", "寸空间"]])
        XCTAssertEqual(model.tableSize?.rows, 2)
        model.input = "id\t名称\n0001"
        await model.convertTable().value
        XCTAssertTrue(model.result.isEmpty)
        XCTAssertNil(model.tableSize)
        XCTAssertTrue(model.error?.contains("第 2 行") == true)
    }

    func testTableDraftIsIndependentAndOldEditorCannotRestoreClearedInput() async {
        let model = DeveloperToolbox()
        model.input = "[1]"
        model.mode = .url
        model.input = "url"
        let urlBinding = model.editorBinding
        model.mode = .table
        model.input = "a,b\n1,2"
        let previous = model.editorBinding
        model.paste("a,b\n3,4")
        previous.wrappedValue = "stale paste"
        XCTAssertEqual(model.input, "a,b\n3,4")
        let old = model.editorBinding
        let task = model.convertTable()
        model.mode = .comparison
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertTrue(model.result.isEmpty)
        XCTAssertNil(model.tableSize)
        model.mode = .table
        old.wrappedValue = "stale table"
        urlBinding.wrappedValue = "stale URL"
        XCTAssertEqual(model.input, "a,b\n3,4")
        XCTAssertEqual(model.json, "[1]")
        XCTAssertEqual(model.url, "url")
        let current = model.editorBinding
        model.clearInput()
        current.wrappedValue = "restore after clear"
        XCTAssertTrue(model.input.isEmpty)
        await model.convertTable().value
        XCTAssertNil(model.error)
        XCTAssertNil(model.tableSize)
    }

    func testTableCancellationAndRejectedPasteNeverExposePreviousOutput() async {
        let model = DeveloperToolbox()
        model.mode = .table
        model.input = "id,name\n1,ok"
        let first = model.convertTable()
        model.firstRowAsKeys = false
        XCTAssertTrue(first.isCancelled)
        let second = model.convertTable()
        model.tableFormat = .tsv
        XCTAssertTrue(second.isCancelled)
        await first.value
        await second.value
        XCTAssertTrue(model.result.isEmpty)
        XCTAssertNil(model.tableSize)
        model.tableFormat = .csv
        await model.convertTable().value
        XCTAssertFalse(model.result.isEmpty)
        for invalid in [nil, "", String(repeating: "x", count: DeveloperToolbox.inputLimit + 1)] {
            model.paste(invalid)
            XCTAssertTrue(model.result.isEmpty)
            XCTAssertEqual(model.input, "id,name\n1,ok")
            XCTAssertNil(model.tableSize)
            XCTAssertNotNil(model.error)
            await model.convertTable().value
            XCTAssertFalse(model.result.isEmpty)
        }
    }
}
