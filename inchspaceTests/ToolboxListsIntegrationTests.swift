import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ToolboxListsIntegrationTests: XCTestCase {
    func testChangingOperationRecomputesWithoutExposingAnOldResult() async throws {
        let model = ToolboxLists()
        XCTAssertFalse(model.canRun)
        model.paste("b\na\nb\nc", into: .a)
        model.paste("c\nd\nb", into: .b)
        model.operation = .onlyA
        let stale = model.editorBinding(for: .a)
        await model.run().value
        XCTAssertTrue(model.showingResults)
        XCTAssertEqual(model.output?.text, "a")
        stale.wrappedValue = "late edit"
        XCTAssertEqual(model.output?.a.duplicates, 1)
        model.operation = .intersection
        XCTAssertNil(model.output)
        XCTAssertTrue(model.showingResults)
        let first = model.run()
        model.operation = .union
        XCTAssertTrue(first.isCancelled)
        await model.run().value
        await first.value
        XCTAssertFalse(model.processing)
        XCTAssertEqual(model.output?.text, "b\na\nc\nd")
        XCTAssertEqual(model.output?.count, 4)
        model.operation = .onlyB
        await model.run().value
        XCTAssertEqual(model.output?.text, "d")
        model.edit()
        XCTAssertFalse(model.showingResults)
        XCTAssertNil(model.output)
        XCTAssertEqual(model.editorBinding(for: .a).wrappedValue, "b\na\nb\nc")
        XCTAssertEqual(model.editorBinding(for: .b).wrappedValue, "c\nd\nb")
    }

    func testSingleListEmptyResultAndByteExactDrafts() async throws {
        let model = ToolboxLists()
        model.paste("é", into: .b)
        XCTAssertTrue(model.canRun)
        model.operation = .intersection
        await model.run().value
        XCTAssertEqual(model.output?.count, 0)
        XCTAssertTrue(model.showingResults)
        model.edit()
        model.editorBinding(for: .a).wrappedValue = "é"
        model.editorBinding(for: .a).wrappedValue = "e\u{301}"
        model.swap()
        model.operation = .union
        await model.run().value
        let text = try XCTUnwrap(model.output?.text)
        XCTAssertTrue(text.utf8.elementsEqual("é\ne\u{301}".utf8))
        XCTAssertEqual(model.output?.count, 2)
        model.operation = .intersection
        model.cancel()
        XCTAssertFalse(model.showingResults)
        XCTAssertNil(model.output)
        XCTAssertNil(model.error)
    }

    func testOversizeEditsAndEmptyClipboardPreserveLastValidDraftAndInvalidateCallbacks() async {
        let model = ToolboxLists()
        model.paste("previous", into: .a)
        model.paste("other", into: .b)
        let editor = model.editorBinding(for: .a)
        editor.wrappedValue = String(repeating: "x", count: DeveloperToolbox.inputLimit + 1)
        editor.wrappedValue = "stale"
        XCTAssertTrue(model.error?.contains("A") == true)
        XCTAssertTrue(model.error?.contains("2 MiB") == true)
        model.paste(nil, into: .b)
        XCTAssertTrue(model.error?.contains("B") == true)
        XCTAssertEqual(model.editorBinding(for: .a).wrappedValue, "previous")
        XCTAssertEqual(model.editorBinding(for: .b).wrappedValue, "other")
        model.clear()
        XCTAssertFalse(model.canRun)
        model.paste("\r\n\r\n", into: .a)
        await model.run().value
        XCTAssertNotNil(model.error)
        XCTAssertFalse(model.showingResults)
        model.paste("  ", into: .a)
        await model.run().value
        XCTAssertNil(model.error)
        XCTAssertEqual(model.output?.text, "  ")
    }

    func testCancelledAndReplacedTasksCannotAffectOtherToolDrafts() async {
        let tools = DeveloperToolbox()
        tools.mode = .table
        tools.input = "name\nvalue"
        tools.mode = .lists
        tools.input = "ignored"
        let lists = tools.lists
        lists.paste("first", into: .a)
        let editor = lists.editorBinding(for: .b)
        let first = lists.run()
        editor.wrappedValue = "second"
        XCTAssertTrue(first.isCancelled)
        let second = lists.run()
        tools.mode = .comparison
        XCTAssertTrue(second.isCancelled)
        editor.wrappedValue = "late"
        await first.value
        await second.value
        XCTAssertFalse(lists.processing)
        XCTAssertNil(lists.output)
        XCTAssertFalse(tools.comparison.canCompare)
        tools.mode = .lists
        XCTAssertEqual(lists.editorBinding(for: .b).wrappedValue, "second")
        let cancelled = lists.run()
        cancelled.cancel()
        await cancelled.value
        XCTAssertFalse(lists.processing)
        XCTAssertFalse(lists.showingResults)
        XCTAssertNil(lists.error)
        let pending = lists.run()
        lists.clear()
        await pending.value
        XCTAssertTrue(pending.isCancelled)
        XCTAssertNil(lists.output)
        XCTAssertFalse(lists.canRun)
        tools.mode = .table
        XCTAssertEqual(tools.input, "name\nvalue")
    }
}
