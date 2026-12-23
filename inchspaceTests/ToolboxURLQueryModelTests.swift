import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ToolboxURLQueryModelTests: XCTestCase {
    private typealias Audit = ToolboxURLParameterAudit

    func testSingleAddressRequiresAAndNeverTreatsWhitespaceAsMissingB() async throws {
        let model = ToolboxURLQueryModel()
        XCTAssertFalse(model.form)
        model.bBinding.wrappedValue = "https://b.example/"
        XCTAssertFalse(model.canCompare)
        await model.compare().value
        XCTAssertNil(model.report)
        model.aBinding.wrappedValue = "https://a.example/?k=1#frag"
        model.bBinding.wrappedValue = " "
        await model.compare().value
        XCTAssertEqual(model.error, Audit.Failure.invalidURL(.b).errorDescription)
        XCTAssertNil(model.report)
        model.bBinding.wrappedValue = ""
        XCTAssertNil(model.error)
        await model.compare().value
        let report = try XCTUnwrap(model.report)
        XCTAssertNil(report.b)
        XCTAssertEqual(report.rows.first?.status, .single)
        XCTAssertTrue(report.a.hasFragment)
        XCTAssertFalse(model.canCompare)
        model.edit()
        model.aBinding.wrappedValue = "https://a.example/?"
        model.bBinding.wrappedValue = "https://b.example/"
        await model.compare().value
        XCTAssertEqual(model.report?.a.query, .explicitEmpty)
        XCTAssertEqual(model.report?.b?.query, .absent)
        XCTAssertNil(model.selectedID)
    }

    func testValuesRequireCurrentSelectionAndAreEscapedOnlyWhenRevealed() async throws {
        let model = ToolboxURLQueryModel()
        model.aBinding.wrappedValue = "https://a.example/?k=%EF%BB%BF%00%0A%E2%80%AE&k=next&left=abc"
        model.bBinding.wrappedValue = "https://b.example/?right=b&k=&k"
        await model.compare().value
        let report = try XCTUnwrap(model.report)
        XCTAssertEqual(report.rows.map(\.key), ["k", "k", "left", "right"])
        XCTAssertEqual(report.rows.map(\.occurrence), [1, 2, 1, 1])
        XCTAssertEqual(report.rows.map(\.status), [.different, .different, .onlyA, .onlyB])
        XCTAssertEqual(report.rows.first?.a?.position, 1)
        XCTAssertEqual(report.rows.first?.b?.position, 2)
        XCTAssertEqual(model.selectedID, 1)
        XCTAssertNil(model.displayValue(.a, for: 1, reportID: report.id))
        model.toggleReveal(2, reportID: report.id)
        XCTAssertFalse(model.isRevealed)
        model.toggleReveal(1, reportID: report.id)
        XCTAssertEqual(model.displayValue(.a, for: 1, reportID: report.id), #"\u{FEFF}\u{0}\u{A}\u{202E}"#)
        XCTAssertEqual(model.displayValue(.b, for: 1, reportID: report.id), "")
        XCTAssertNil(model.displayValue(.a, for: 2, reportID: report.id))
        model.select(2, reportID: report.id)
        XCTAssertFalse(model.isRevealed)
        model.toggleReveal(2, reportID: report.id)
        XCTAssertEqual(model.displayValue(.a, for: 2, reportID: report.id), "next")
        XCTAssertNil(model.displayValue(.b, for: 2, reportID: report.id))
        model.hideValues()
        XCTAssertNil(model.displayValue(.a, for: 2, reportID: report.id))
        XCTAssertEqual(model.selectedID, 2)
        model.select(999, reportID: report.id)
        XCTAssertEqual(model.selectedID, 2)
        model.toggleReveal(2, reportID: report.id)
        model.toggleReveal(2, reportID: report.id)
        XCTAssertFalse(model.isRevealed)
    }

    func testEmptyAndMissingValuesAloneNeverOfferAReveal() async throws {
        let model = ToolboxURLQueryModel()
        model.aBinding.wrappedValue = "https://a.example/?empty=&missing&bare&left="
        model.bBinding.wrappedValue = "https://b.example/?empty=&missing=&bare&right&hasValue=b"
        await model.compare().value
        let report = try XCTUnwrap(model.report)
        for row in report.rows {
            model.select(row.id, reportID: report.id)
            model.toggleReveal(row.id, reportID: report.id)
            XCTAssertEqual(model.isRevealed, row.key == "hasValue")
        }
    }

    func testFormChangeKeepsRawDraftsButOldReportActionsCannotAffectReusedRowNumbers() async throws {
        let model = ToolboxURLQueryModel()
        let a = "https://a.example/?k=+%2B&v=2", b = "https://b.example/?k=%20%2B"
        let previous = model.aBinding
        previous.wrappedValue = a
        model.bBinding.wrappedValue = b
        await model.compare().value
        let first = try XCTUnwrap(model.report)
        XCTAssertEqual(first.rows.first?.status, .different)
        model.toggleReveal(1, reportID: first.id)
        XCTAssertEqual(model.displayValue(.a, for: 1, reportID: first.id), "++")
        previous.wrappedValue = "late editor"
        XCTAssertEqual(model.report?.id, first.id)
        model.form = true
        XCTAssertNil(model.report)
        XCTAssertFalse(model.isRevealed)
        XCTAssertEqual([model.a, model.b], [a, b])
        await model.compare().value
        let second = try XCTUnwrap(model.report)
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertTrue(second.form)
        XCTAssertEqual(second.rows.first?.status, .same)
        model.select(2, reportID: first.id)
        model.toggleReveal(1, reportID: first.id)
        XCTAssertEqual(model.selectedID, 1)
        XCTAssertFalse(model.isRevealed)
        model.toggleReveal(1, reportID: second.id)
        XCTAssertNil(model.displayValue(.a, for: 1, reportID: first.id))
        XCTAssertEqual(model.displayValue(.a, for: 1, reportID: second.id), #"\u{20}+"#)
        model.edit()
        XCTAssertNil(model.selectedID)
        XCTAssertNil(model.report)
        XCTAssertFalse(model.isRevealed)
        XCTAssertEqual([model.a, model.b], [a, b])
    }

    func testExactUTF8LimitAndNormalizationEditsDoNotSilentlyDropB() async throws {
        let model = ToolboxURLQueryModel()
        let prefix = "https://b.example/?v="
        let maximum = prefix + String(repeating: "a", count: Audit.inputByteLimit - prefix.utf8.count)
        model.aBinding.wrappedValue = "https://a.example/?v=é"
        let old = model.bBinding
        old.wrappedValue = maximum
        XCTAssertEqual(model.b.utf8.count, 32 * 1024)
        let initial = model.editorID
        old.wrappedValue = maximum + "é"
        XCTAssertNotEqual(initial, model.editorID)
        XCTAssertTrue(model.error?.contains("B 侧") == true)
        old.wrappedValue = ""
        XCTAssertEqual(model.b, maximum)
        await model.compare().value
        XCTAssertEqual(model.report?.b?.count, 1)
        let decomposed = "https://a.example/?v=e\u{301}"
        model.aBinding.wrappedValue = decomposed
        XCTAssertNil(model.report)
        XCTAssertTrue(model.a.utf8.elementsEqual(decomposed.utf8))
        model.bBinding.wrappedValue = prefix + "é"
        await model.compare().value
        XCTAssertEqual(model.report?.rows.first?.status, .different)
        model.bBinding.wrappedValue = prefix + String(repeating: "&v=1", count: 200)
        await model.compare().value
        XCTAssertEqual(model.error, Audit.Failure.tooManyItems(.b).errorDescription)
        XCTAssertNil(model.report)
    }

    func testMalformedOrUnexpectedErrorsNeverEchoTheInput() async throws {
        let model = ToolboxURLQueryModel()
        for invalid in ["https://private.example/?k=%FF", "https://private.example/?k=1\nhttps://b.example/",
                        "https://user:private@a.example/?k=1"] {
            model.aBinding.wrappedValue = invalid
            await model.compare().value
            XCTAssertNil(model.report)
            let message = try XCTUnwrap(model.error)
            XCTAssertFalse(message.contains("private"))
            XCTAssertFalse(message.contains("%FF"))
        }
        let other = ToolboxURLQueryModel { input, _, _ in
            throw NSError(domain: "audit", code: 1, userInfo: [NSLocalizedDescriptionKey: input])
        }
        other.aBinding.wrappedValue = "https://a.example/?k=private"
        await other.compare().value
        XCTAssertFalse(try XCTUnwrap(other.error).contains("private"))
    }

    func testClearAndLeaveRejectPreviouslyBoundEditorsAndClosedSessionCannotRestart() async throws {
        let model = ToolboxURLQueryModel()
        model.form = true
        let a = model.aBinding, b = model.bBinding
        a.wrappedValue = "https://a.example/?k=1"
        b.wrappedValue = "https://b.example/?k=2"
        model.clear()
        a.wrappedValue = "late A"
        b.wrappedValue = "late B"
        XCTAssertEqual([model.a, model.b], ["", ""])
        XCTAssertFalse(model.form)
        model.aBinding.wrappedValue = "https://a.example/?k=1"
        await model.compare().value
        let id = try XCTUnwrap(model.report?.id)
        model.toggleReveal(1, reportID: id)
        model.leave()
        model.aBinding.wrappedValue = "late"
        model.form = true
        await model.compare().value
        XCTAssertFalse(model.canCompare)
        XCTAssertFalse(model.isRevealed)
        XCTAssertFalse(model.form)
        XCTAssertTrue(model.a.isEmpty)
        XCTAssertNil(model.report)
        XCTAssertNil(model.error)
    }

    private actor Gate {
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false
        func wait() async {
            if !released { await withCheckedContinuation { waiter = $0 } }
        }
        func release() {
            released = true
            waiter?.resume()
            waiter = nil
        }
    }

    func testDelayedSuccessOrFailureCannotReplaceCurrentReportOrClearCurrentWorker() async throws {
        let old = try await Audit.compare("https://old.example/?first=1")
        let new = try await Audit.compare("https://new.example/?second=2")
        for fails in [false, true] {
            let oldGate = Gate(), newGate = Gate()
            let started = expectation(description: "first audit started")
            let model = ToolboxURLQueryModel { input, _, _ in
                if input == "first" {
                    started.fulfill()
                    await oldGate.wait()
                    if fails { throw Audit.Failure.invalidURL(.a) }
                    return old
                }
                await newGate.wait()
                return new
            }
            model.aBinding.wrappedValue = "first"
            let first = model.compare()
            await fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(first, model.compare())
            model.aBinding.wrappedValue = "second"
            let second = model.compare()
            if fails { await newGate.release(); await second.value }
            await oldGate.release()
            await first.value
            XCTAssertEqual(model.processing, !fails)
            if !fails { await newGate.release(); await second.value }
            XCTAssertEqual(model.report?.id, new.id)
            XCTAssertNil(model.error)
            XCTAssertFalse(model.processing)
        }
    }

    func testCancelClearAndLeaveDiscardLateReportsEvenIfEngineIgnoresCancellation() async throws {
        let report = try await Audit.compare("https://a.example/?k=1")
        for action in ["cancel", "clear", "leave", "task", "form"] {
            let gate = Gate()
            let started = expectation(description: "audit started")
            let model = ToolboxURLQueryModel { _, _, _ in
                started.fulfill()
                await gate.wait()
                return report
            }
            model.aBinding.wrappedValue = "draft"
            let task = model.compare()
            await fulfillment(of: [started], timeout: 2)
            switch action {
            case "cancel": model.cancel()
            case "clear": model.clear()
            case "leave": model.leave()
            case "task": task.cancel()
            default: model.form = true
            }
            await gate.release()
            await task.value
            XCTAssertNil(model.report)
            XCTAssertNil(model.error)
            XCTAssertFalse(model.processing)
            XCTAssertEqual(model.a, ["clear", "leave"].contains(action) ? "" : "draft")
        }
    }
}
