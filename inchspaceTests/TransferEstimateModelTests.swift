import AppKit
import SwiftUI
import XCTest
@testable import inchspace

nonisolated final class TransferEstimateModelTests: XCTestCase {
    private typealias Failure = TransferEstimateCalculator.Failure

    @MainActor func testModesShareOnlyTheSizeAndIgnoreInvalidInactiveDrafts() throws {
        let model = TransferEstimateModel()
        XCTAssertEqual(model.mode, .duration)
        XCTAssertEqual(model.sizeUnit, .gb)
        XCTAssertEqual(model.speedUnit, .mbps)
        XCTAssertFalse(model.canCalculate)
        model.sizeBinding.wrappedValue = "1"
        XCTAssertFalse(model.canCalculate)
        model.speedBinding.wrappedValue = "100"
        model.calculate()
        XCTAssertEqual(model.output?.durationSeconds, 80)
        model.sizeUnit = .gib
        model.calculate()
        XCTAssertEqual(model.output?.durationSeconds, 86)
        model.speedUnit = .mebibytesPerSecond
        model.speedBinding.wrappedValue = "1"
        model.calculate()
        XCTAssertEqual(model.output?.durationSeconds, 1_024)
        let staleSize = model.sizeBinding, staleSpeed = model.speedBinding
        model.mode = .rate
        staleSpeed.wrappedValue = "lost"
        staleSize.wrappedValue = "lost"
        XCTAssertNil(model.output)
        XCTAssertEqual(model.size, "1")
        XCTAssertEqual(model.sizeUnit, .gib)
        XCTAssertEqual(model.targetUnit, .mbps)
        model.minutesBinding.wrappedValue = "60"
        model.calculate()
        XCTAssertEqual(model.error, Failure.invalidMinute.errorDescription)
        let oldMinutes = model.minutesBinding
        model.mode = .duration
        XCTAssertNil(model.error)
        oldMinutes.wrappedValue = "20"
        XCTAssertEqual(model.minutes, "60")
        model.calculate()
        XCTAssertEqual(model.output?.durationSeconds, 1_024)
        model.speedBinding.wrappedValue = "bad-speed"
        model.mode = .rate
        model.minutesBinding.wrappedValue = "20"
        model.targetUnit = .gbps
        model.calculate()
        let output = try XCTUnwrap(model.output)
        XCTAssertEqual(output.durationSeconds, 1_200)
        XCTAssertEqual(output.targetUnit, .gbps)
        XCTAssertEqual(output.targetRateMilliUnits, 8)
        XCTAssertFalse(output.summary.contains("bad-speed"))
        model.mode = .duration
        XCTAssertEqual(model.speedUnit, .mebibytesPerSecond)
        XCTAssertEqual(model.speed, "bad-speed")
    }

    @MainActor func testEmptyTimeComponentsAreZeroButTheTotalMustBePositive() {
        let model = TransferEstimateModel()
        model.mode = .rate
        XCTAssertFalse(model.canCalculate)
        model.sizeBinding.wrappedValue = "10"
        XCTAssertTrue(model.canCalculate)
        model.calculate()
        XCTAssertEqual(model.error, Failure.zeroDuration.errorDescription)
        model.minutesBinding.wrappedValue = "20"
        XCTAssertNil(model.error)
        model.calculate()
        XCTAssertEqual(model.output?.requiredBitsPerSecond, 66_666_667)
        XCTAssertEqual(model.output?.targetRateMilliUnits, 66_667)
        model.secondsBinding.wrappedValue = "60"
        model.calculate()
        XCTAssertNil(model.output)
        XCTAssertEqual(model.error, Failure.invalidSecond.errorDescription)
        model.secondsBinding.wrappedValue = "59"
        model.minutesBinding.wrappedValue = "59"
        model.hoursBinding.wrappedValue = "1"
        model.calculate()
        XCTAssertEqual(model.output?.durationSeconds, 7_199)
    }

    @MainActor func testMultilineAndNonNumericInputIsNeverTruncatedOrQuotedInTheError() throws {
        let model = TransferEstimateModel()
        model.sizeBinding.wrappedValue = "1"
        model.speedBinding.wrappedValue = "10"
        for (mode, key) in fieldBindings {
            model.mode = mode
            let editor = model[keyPath: key]
            for value in ["1\r\n2", "1\nprivate-text", "1\u{2028}2", "１", " 1", "1e4"] {
                editor.wrappedValue = value
                XCTAssertTrue(editor.wrappedValue.utf8.elementsEqual(value.utf8))
                model.calculate()
                XCTAssertNil(model.output)
                XCTAssertFalse(try XCTUnwrap(model.error).contains("private-text"))
            }
            editor.wrappedValue = "1"
            model.calculate()
            XCTAssertNotNil(model.output)
        }
    }

    @MainActor private var fieldBindings: [(TransferEstimateModel.Mode, KeyPath<TransferEstimateModel, Binding<String>>)] {
        [(.duration, \.sizeBinding), (.duration, \.speedBinding), (.rate, \.hoursBinding),
         (.rate, \.minutesBinding), (.rate, \.secondsBinding)]
    }

    @MainActor func testOversizePasteRetainsPreviousDraftAndRetiresTheOldEditorForEveryField() throws {
        let model = TransferEstimateModel()
        model.sizeBinding.wrappedValue = "1"
        model.speedBinding.wrappedValue = "1"
        let accepted = String(repeating: "0", count: 255) + "1"
        for (mode, key) in fieldBindings {
            model.mode = mode
            let editor = model[keyPath: key]
            editor.wrappedValue = accepted
            model.calculate()
            XCTAssertNotNil(model.output)
            let id = model.editorID
            editor.wrappedValue = String(repeating: "超", count: 86)
            XCTAssertNil(model.output)
            XCTAssertNotEqual(model.editorID, id)
            XCTAssertTrue(try XCTUnwrap(model.error).contains("256 字节"))
            editor.wrappedValue = "9"
            XCTAssertEqual(model[keyPath: key].wrappedValue, accepted)
            model[keyPath: key].wrappedValue = "1"
            XCTAssertNil(model.error)
        }
    }

    @MainActor func testOnlyTheCurrentSummaryCopiesAndOldFeedbackCannotDismissNewFeedback() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = TransferEstimateModel()
        model.sizeBinding.wrappedValue = "1"
        model.speedBinding.wrappedValue = "100"
        for mode in TransferEstimateModel.Mode.allCases {
            model.mode = mode
            if mode == .rate { model.secondsBinding.wrappedValue = "30" }
            let before = board.changeCount
            model.copy(revision: model.revision, to: board)
            model.calculate()
            XCTAssertEqual(board.changeCount, before)
            let token = model.revision
            model.copy(revision: token, to: board)
            XCTAssertEqual(board.string(forType: .string), try XCTUnwrap(model.output).summary)
            let first = try XCTUnwrap(model.feedback)
            XCTAssertTrue(first.success)
            model.copy(revision: token, to: board)
            model.clearFeedback(first.id)
            let latest = try XCTUnwrap(model.feedback)
            model.clearFeedback(latest.id)
            XCTAssertNil(model.feedback)
            let writes = board.changeCount
            model.calculate()
            XCTAssertNotEqual(model.revision, token)
            model.copy(revision: token, to: board)
            XCTAssertEqual(board.changeCount, writes)
        }
    }

    @MainActor func testEveryEditInvalidatesTheResultAndBlocksOldCopyEvenAfterRecalculation() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = TransferEstimateModel()
        model.sizeBinding.wrappedValue = "1"
        model.speedBinding.wrappedValue = "100"
        let changes: [() -> Void] = [
            { model.sizeBinding.wrappedValue = "2" }, { model.speedBinding.wrappedValue = "50" },
            { model.sizeUnit = .gib }, { model.speedUnit = .gbps }, { model.mode = .rate },
            { model.hoursBinding.wrappedValue = "1" }, { model.minutesBinding.wrappedValue = "2" },
            { model.secondsBinding.wrappedValue = "3" }, { model.targetUnit = .megabytesPerSecond },
            { model.hoursBinding.wrappedValue = String(repeating: "1", count: 257) }, { model.leave() }, { model.reset() }
        ]
        for change in changes {
            if model.mode == .rate && model.hours.isEmpty { model.hoursBinding.wrappedValue = "2" }
            model.calculate()
            let token = model.revision
            model.copy(revision: token, to: board)
            XCTAssertTrue(try XCTUnwrap(model.feedback).success)
            let writes = board.changeCount
            change()
            XCTAssertNil(model.feedback)
            XCTAssertNil(model.output)
            model.copy(revision: token, to: board)
            model.calculate()
            model.copy(revision: token, to: board)
            XCTAssertEqual(board.changeCount, writes)
        }
    }

    @MainActor func testLeaveKeepsDraftsAndResetClearsBothDraftsWithoutSwitchingMode() {
        let model = TransferEstimateModel()
        model.sizeUnit = .mib
        model.speedUnit = .mebibytesPerSecond
        model.sizeBinding.wrappedValue = "2"
        model.speedBinding.wrappedValue = "5"
        model.mode = .rate
        model.targetUnit = .gbps
        model.hoursBinding.wrappedValue = "3"
        model.minutesBinding.wrappedValue = "4"
        model.secondsBinding.wrappedValue = "5"
        model.calculate()
        let beforeLeave = model.hoursBinding
        model.leave()
        beforeLeave.wrappedValue = "9"
        XCTAssertNil(model.output)
        XCTAssertEqual([model.size, model.speed, model.hours, model.minutes, model.seconds], ["2", "5", "3", "4", "5"])
        let beforeReset = model.sizeBinding
        model.reset()
        beforeReset.wrappedValue = "8"
        XCTAssertEqual(model.mode, .rate)
        XCTAssertEqual([model.size, model.speed, model.hours, model.minutes, model.seconds], ["", "", "", "", ""])
        XCTAssertEqual(model.sizeUnit, .gb)
        XCTAssertEqual(model.speedUnit, .mbps)
        XCTAssertEqual(model.targetUnit, .mbps)
        XCTAssertFalse(model.canCalculate)
    }
}
