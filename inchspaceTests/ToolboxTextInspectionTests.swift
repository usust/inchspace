import XCTest
@testable import inchspace

final class ToolboxTextInspectionTests: XCTestCase {
    func testCountsMixedLineEndingsTrailingWhitespaceAndSpecialScalars() throws {
        let input = "\u{FEFF}one \t\r\ntwo\u{200B}\rthree\u{FEFF}\n"
        let output = try ToolboxTextInspection.analyze(input)

        XCTAssertEqual(output.byteCount, input.utf8.count)
        XCTAssertEqual(output.lineCount, 3)
        XCTAssertEqual(output.lfCount, 1)
        XCTAssertEqual(output.crlfCount, 1)
        XCTAssertEqual(output.crCount, 1)
        XCTAssertTrue(output.mixedLineEndings)
        XCTAssertEqual(output.trailingSpaceCount, 1)
        XCTAssertEqual(output.trailingTabCount, 1)
        XCTAssertEqual(output.trailingSpaceByteCount, 1)
        XCTAssertEqual(output.trailingTabByteCount, 1)
        XCTAssertEqual(output.tabCount, 1)
        XCTAssertEqual(output.zeroWidthSpaceCount, 1)
        XCTAssertEqual(output.bomCount, 1)
        XCTAssertEqual(output.internalFEFFCount, 1)
        XCTAssertEqual(output.examples(for: .crlf).first?.line, 1)
        XCTAssertEqual(output.examples(for: .zeroWidthSpace).first?.line, 2)
        XCTAssertEqual(output.examples(for: .internalFEFF).first?.line, 3)
        XCTAssertTrue(output.examples(for: .bom).first?.snippet.contains("\\u{FEFF}") == true)
    }

    func testPhysicalLineSemanticsDoNotCreateAnExtraLineAfterTerminator() throws {
        let values: [(String, Int)] = [
            ("", 0), ("a", 1), ("\n", 1), ("\r", 1), ("\r\n", 1),
            ("\n\n", 2), ("a\r\nb", 2), ("a\rb\nc", 3)
        ]
        for (text, expected) in values {
            XCTAssertEqual(try ToolboxTextInspection.analyze(text).lineCount, expected, text.debugDescription)
        }
    }

    func testTrailingWhitespaceCountsLinesWhileKeepingTabOccurrencesIndependent() throws {
        let output = try ToolboxTextInspection.analyze("a  \n\t\t\n")
        XCTAssertEqual(output.trailingSpaceCount, 1)
        XCTAssertEqual(output.trailingSpaceByteCount, 2)
        XCTAssertEqual(output.trailingTabCount, 1)
        XCTAssertEqual(output.trailingTabByteCount, 2)
        XCTAssertEqual(output.tabCount, 2)
    }

    func testExamplesAreBoundedAndEscapeControlsBackslashesAndBidiScalars() throws {
        let long = String(repeating: "x", count: 10_000)
        let text = long + "\\ \t\u{202E}\u{200B}" + long
        let output = try ToolboxTextInspection.analyze(text)
        for category in ToolboxTextInspection.Category.allCases {
            XCTAssertLessThanOrEqual(output.examples(for: category).count, ToolboxTextInspection.maxExamples)
            for sample in output.examples(for: category) {
                XCTAssertLessThanOrEqual(sample.snippet.utf8.count, ToolboxTextInspection.snippetDisplayByteLimit)
                XCTAssertFalse(sample.snippet.contains("\u{202E}"))
            }
        }
        XCTAssertTrue(output.examples(for: .tab).first?.snippet.contains("\\u{9}") == true)
        XCTAssertTrue(output.examples(for: .zeroWidthSpace).first?.snippet.contains("\\u{200B}") == true)
    }

    func testSamplesPreserveTheCompleteHitWithEscapedOrMultibyteContext() throws {
        for context in [String(repeating: " ", count: 100), String(repeating: "文", count: 100),
                        String(repeating: "\u{301}", count: 10_000), String(repeating: "🙌", count: 100) + "x"] {
            let output = try ToolboxTextInspection.analyze(context + "\u{200B}" + context + "\r\n")
            let sample = try XCTUnwrap(output.examples(for: .zeroWidthSpace).first)
            XCTAssertEqual(sample.bytePosition, context.utf8.count + 1)
            XCTAssertLessThanOrEqual(sample.snippet.utf8.count, ToolboxTextInspection.snippetDisplayByteLimit)
            XCTAssertTrue(sample.snippet.contains("⟦\\u{200B}⟧"))
            XCTAssertFalse(sample.snippet.contains("\u{FFFD}"))
            XCTAssertTrue(output.examples(for: .crlf).first?.snippet.contains("⟦\\u{D}\\u{A}⟧") == true)
        }
        let escaped = try ToolboxTextInspection.analyze("⟦\\⟧\u{FE0F}\u{A0}\u{200B}")
        XCTAssertEqual(escaped.examples(for: .zeroWidthSpace).first?.snippet,
                       "\\u{27E6}\\u{5C}\\u{27E7}\\u{FE0F}\\u{A0}⟦\\u{200B}⟧")
    }

    func testExactInputLimitAndCancellation() async throws {
        let exact = String(repeating: "a", count: ToolboxTextInspection.inputLimit)
        XCTAssertEqual(try ToolboxTextInspection.analyze(exact).byteCount, ToolboxTextInspection.inputLimit)
        XCTAssertThrowsError(try ToolboxTextInspection.analyze(exact + "a"))

        let task = Task {
            try ToolboxTextInspection.analyze(String(repeating: "x", count: 100_000))
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled inspection should not produce a result")
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testInspectionModeAppearsInToolAndSettingsSearch() {
        let index = WorkspaceSearchIndex()
        let entries = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        XCTAssertEqual(index.matches("零宽空格", entries: entries, kind: .tool).first?.id,
                       .toolboxMode(.inspection))
        XCTAssertEqual(SettingsSearchEntry.matches("BOM").first?.target, .toolboxMode(.inspection))
        XCTAssertTrue(SidebarDestination.toolbox.matches("文本检查"))
    }

    @MainActor
    func testInspectionDraftAndResultRemainIndependentAndOldAnalysisCannotWriteBack() async {
        let model = DeveloperToolbox()
        model.mode = .inspection
        model.input = "a\t\n"
        let firstID = model.editorID
        let oldBinding = model.editorBinding
        let first = model.inspectText()
        model.input = "new\u{200B}"
        XCTAssertEqual(model.editorID, firstID)
        XCTAssertEqual(model.inspection, "new\u{200B}")
        XCTAssertNil(model.inspectionResult)
        await first.value
        XCTAssertNil(model.inspectionResult)

        await model.inspectText().value
        XCTAssertEqual(model.inspectionResult?.zeroWidthSpaceCount, 1)
        model.mode = .json
        XCTAssertNil(model.inspectionResult)
        model.input = "{}"
        XCTAssertEqual(model.json, "{}")
        oldBinding.wrappedValue = "stale after mode switch"
        XCTAssertEqual(model.json, "{}")
        model.mode = .inspection
        XCTAssertEqual(model.inspection, "new\u{200B}")
    }
}
