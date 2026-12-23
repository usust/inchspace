import Observation
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ToolboxComparisonTests: XCTestCase {
    func testSingleSidedChangesReverseWhenSwapped() async {
        let model = ToolboxComparison()
        XCTAssertFalse(model.canCompare)
        await model.compare().value
        XCTAssertNil(model.difference)

        model.paste("第一行\n第二行", into: .original)
        XCTAssertTrue(model.canCompare)
        await model.compare().value
        XCTAssertEqual(model.difference?.counts[.removed], 2)
        XCTAssertEqual(model.target, 0)

        model.swap()
        XCTAssertTrue(model.original.isEmpty)
        XCTAssertEqual(model.revised, "第一行\n第二行")
        XCTAssertNil(model.difference)
        await model.compare().value
        XCTAssertEqual(model.difference?.counts[.added], 2)
        XCTAssertEqual(model.difference?.hunks, [0])
        XCTAssertFalse(model.canMoveNext)
    }

    func testNavigationTracksIndependentEditsIncludingCRLFAndFinalNewline() async throws {
        let model = ToolboxComparison()
        model.paste("start\nold\nmiddle\nfinal\r\nend", into: .original)
        model.paste("start\nnew\nmiddle\nfinal\nend\n", into: .revised)
        await model.compare().value
        let diff = try XCTUnwrap(model.difference)
        XCTAssertEqual(diff.hunks, [1, 3, 5])
        XCTAssertEqual(diff.remote[3], "final␍")
        XCTAssertEqual(diff.counts[.changed], 2)
        XCTAssertEqual(diff.counts[.added], 1)
        XCTAssertFalse(model.canMovePrevious)
        model.move(by: -1)
        XCTAssertEqual(model.target, 1)
        model.move(by: 1)
        XCTAssertTrue(model.canMoveNext)
        XCTAssertTrue(model.canMovePrevious)
        XCTAssertEqual(model.target, 3)
        model.move(by: 1)
        model.move(by: 1)
        XCTAssertFalse(model.canMoveNext)
        XCTAssertEqual(model.target, 5)
        model.move(by: -1)
        XCTAssertEqual(model.current, 1)
        model.edit()
        XCTAssertNil(model.target)
        XCTAssertEqual(model.current, 0)
        XCTAssertNil(model.difference)
        XCTAssertTrue(model.revised.hasSuffix("\n"))
    }

    func testCanonicalEquivalenceStillPublishesAndComparesRawUTF8() async throws {
        let model = ToolboxComparison()
        let composed = "café", decomposed = "cafe\u{301}"
        model.paste(composed, into: .original)
        model.paste(composed, into: .revised)
        await model.compare().value
        XCTAssertTrue(try XCTUnwrap(model.difference).hunks.isEmpty)
        XCTAssertNil(model.target)
        XCTAssertFalse(model.canMoveNext)

        model.edit()
        let changed = expectation(description: "Unicode normalization change observed")
        withObservationTracking { _ = model.revised } onChange: { changed.fulfill() }
        model.editorBinding(for: .revised).wrappedValue = decomposed
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertTrue(model.revised.utf8.elementsEqual(decomposed.utf8))
        await model.compare().value
        XCTAssertEqual(model.difference?.counts[.changed], 1)
        model.swap()
        XCTAssertTrue(model.original.utf8.elementsEqual(decomposed.utf8))
        XCTAssertTrue(model.revised.utf8.elementsEqual(composed.utf8))
    }

    func testLongLinesUseSegmentsWithoutLosingUnicode() async throws {
        let model = ToolboxComparison()
        let text = String(repeating: "寸🌗", count: 1200)
        model.paste(text, into: .original)
        model.paste(text + "!", into: .revised)
        await model.compare().value
        let diff = try XCTUnwrap(model.difference)
        XCTAssertTrue(diff.segmented)
        XCTAssertEqual(diff.remote.joined(), text)
        XCTAssertEqual(diff.local.joined(), text + "!")
        XCTAssertEqual(model.target, diff.rows.last?.id)
    }

    func testInvalidPastesAndOversizeTypingPreserveBothDrafts() {
        let model = ToolboxComparison()
        let limit = String(repeating: "🧭", count: DeveloperToolbox.inputLimit / 4)
        model.paste(limit, into: .original)
        model.paste("right", into: .revised)
        XCTAssertNil(model.error)
        model.paste(nil, into: .original)
        XCTAssertNotNil(model.error)
        model.paste("", into: .revised)
        XCTAssertNotNil(model.error)
        model.paste(limit + "!", into: .revised)
        XCTAssertTrue(model.error?.contains("2 MiB") == true)
        let editor = model.editorBinding(for: .original)
        editor.wrappedValue = limit + "!"
        editor.wrappedValue = "late edit"
        XCTAssertTrue(model.error?.contains("2 MiB") == true)
        XCTAssertEqual(model.original, limit)
        XCTAssertEqual(model.revised, "right")
        model.clear()
        XCTAssertNil(model.error)
        XCTAssertFalse(model.canCompare)
    }

    func testEditingCancelsObsoleteWorkAndOnlyTheLatestComparisonPublishes() async {
        let model = ToolboxComparison()
        model.paste("left", into: .original)
        let editor = model.editorBinding(for: .revised)
        let old = model.compare()
        XCTAssertTrue(model.processing)
        XCTAssertFalse(model.canCompare)
        editor.wrappedValue = "right"
        XCTAssertTrue(old.isCancelled)
        let latest = model.compare()
        await old.value
        await latest.value
        XCTAssertFalse(model.processing)
        XCTAssertEqual(model.difference?.counts[.changed], 1)
        editor.wrappedValue = "late edit"
        XCTAssertEqual(model.revised, "right")
        XCTAssertEqual(model.difference?.local, ["right"])
    }

    func testCancelClearAndSwapInvalidateInFlightResults() async {
        let model = ToolboxComparison()
        model.paste("left", into: .original)
        let cancelled = model.compare()
        model.cancel()
        await cancelled.value
        XCTAssertTrue(cancelled.isCancelled)
        XCTAssertFalse(model.processing)
        XCTAssertNil(model.difference)
        let external = model.compare()
        external.cancel()
        await external.value
        XCTAssertFalse(model.processing)
        XCTAssertNil(model.error)
        let swapped = model.compare()
        model.swap()
        await swapped.value
        XCTAssertTrue(swapped.isCancelled)
        XCTAssertEqual(model.revised, "left")
        let editor = model.editorBinding(for: .revised)
        let cleared = model.compare()
        model.clear()
        editor.wrappedValue = "late edit"
        await cleared.value
        XCTAssertTrue(cleared.isCancelled)
        XCTAssertFalse(model.canCompare)
        XCTAssertNil(model.difference)
    }

    func testSwitchingModesKeepsDraftsIsolatedAndDropsStaleResults() async {
        let tools = DeveloperToolbox()
        tools.input = "[1]"
        tools.mode = .url
        tools.input = "path%20name"
        let urlEditor = tools.editorBinding
        tools.mode = .comparison
        tools.input = "ignored"
        tools.paste("ignored")
        urlEditor.wrappedValue = "late edit"
        XCTAssertTrue(tools.editorBinding.wrappedValue.isEmpty)
        let model = tools.comparison
        model.paste("first", into: .original)
        model.paste("second", into: .revised)
        let editor = model.editorBinding(for: .original)
        let pending = model.compare()
        tools.mode = .time
        tools.timestamp = "1234"
        await pending.value
        XCTAssertTrue(pending.isCancelled)
        XCTAssertNil(model.difference)
        tools.mode = .comparison
        editor.wrappedValue = "late edit"
        XCTAssertEqual(model.original, "first")
        XCTAssertEqual(model.revised, "second")
        await model.compare().value
        XCTAssertNotNil(model.difference)
        tools.mode = .json
        XCTAssertNil(model.difference)
        XCTAssertEqual(tools.input, "[1]")
        XCTAssertEqual(tools.url, "path%20name")
        XCTAssertEqual(tools.timestamp, "1234")
    }
}
