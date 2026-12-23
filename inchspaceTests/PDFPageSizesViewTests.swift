import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class PDFPageSizesViewTests: XCTestCase {
    private let a4 = PDFPageSizeReport.Size(widthTenths: 2100, heightTenths: 2970)
    private let letter = PDFPageSizeReport.Size(widthTenths: 2159, heightTenths: 2794)

    private func page(_ number: Int, size: PDFPageSizeReport.Size?, cropped: Bool = false) -> PDFPageSizeReport.Page {
        .init(number: number, size: size, mediaSize: size, rotation: size == nil ? nil : 0, isCropped: cropped)
    }

    func testFilterAndLocationKeepOriginalPageNumbersAndSelectionInSync() {
        let report = PDFPageSizeReport(pages: [
            page(1, size: a4), page(2, size: letter), page(3, size: nil), page(4, size: a4, cropped: true)
        ])
        var selection = PDFPageSizesSelection(report: report)
        XCTAssertEqual(selection.selected, 1)

        selection.show(.cropped, in: report)
        XCTAssertEqual(selection.selected, 4)
        XCTAssertEqual(selection.filter.pages(in: report).map(\.number), [4])

        selection.input = "2"
        XCTAssertTrue(selection.locate(in: report))
        XCTAssertEqual(selection.filter, .all)
        XCTAssertEqual(selection.selected, 2)
        XCTAssertEqual(selection.input, "")
        XCTAssertEqual(selection.locationRequest, 1)

        selection.input = "3"
        XCTAssertTrue(selection.locate(in: report))
        XCTAssertEqual(selection.selected, 3)
        XCTAssertEqual(selection.locationRequest, 2)
    }

    func testInvalidLocationPreservesFilterSelectionAndTypedText() {
        let report = PDFPageSizeReport(pages: [page(1, size: a4), page(2, size: letter)])
        var selection = PDFPageSizesSelection(report: report)
        selection.show(.landscape, in: report)
        let selected = selection.selected
        selection.input = "3"

        XCTAssertFalse(selection.locate(in: report))
        XCTAssertEqual(selection.filter, .landscape)
        XCTAssertEqual(selection.selected, selected)
        XCTAssertEqual(selection.input, "3")
        XCTAssertTrue(selection.invalid)
        XCTAssertEqual(selection.locationRequest, 0)
    }

    func testOtherFilterIsUnavailableWithoutAUniqueMainSize() {
        let report = PDFPageSizeReport(pages: [page(1, size: a4), page(2, size: letter), page(3, size: nil)])
        XCTAssertNil(report.mainSize)
        XCTAssertTrue(PDFPageSizesSelection.Filter.other.pages(in: report).isEmpty)
        XCTAssertEqual(PDFPageSizesSelection.mainDescription(report), "最多页数的规格并列，未指定主规格")

        let unknownOnly = PDFPageSizeReport(pages: [page(1, size: nil)])
        XCTAssertNil(unknownOnly.mainSize)
        XCTAssertTrue(PDFPageSizesSelection.Filter.other.pages(in: unknownOnly).isEmpty)
        XCTAssertEqual(PDFPageSizesSelection.mainDescription(unknownOnly), "所有页面均无法判定尺寸")
    }

    private func resultsWindow(_ report: PDFPageSizeReport) async throws -> (NSWindow, NSView, PDFPageSizesModel) {
        let model = PDFPageSizesModel(scanner: { _ in report })
        model.load(URL(fileURLWithPath: "/synthetic/pdf-page-sizes.pdf"))
        let deadline = ContinuousClock.now + .seconds(3)
        while model.isBusy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.report?.id, report.id)

        let suite = "PDFPageSizesViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let host = NSHostingView(rootView: PDFPageSizesView(model: model)
            .environment(\.compactToolHeader, true)
            .defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(x: -20_000, y: -20_000, width: 540, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host, model)
    }

    func testReturnRevealsTheSelectedPageAcrossTheEntireDocument() async throws {
        let report = PDFPageSizeReport(pages: (1...2_000).map { page($0, size: $0 == 999 ? nil : a4) })
        let (window, host, _) = try await resultsWindow(report)
        defer { window.close() }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            for child in view.subviews { if let match = find(type, in: child) { return match } }
            return nil
        }
        let field = try XCTUnwrap(find(NSSearchField.self, in: host))
        let table = try XCTUnwrap(find(NSTableView.self, in: host))
        XCTAssertEqual(table.numberOfRows, 2_000)
        for number in [2_000, 1, 999, 999] {
            // Repeating a jump must also scroll a manually hidden selection back into view.
            if table.selectedRow == number - 1 { table.scrollRowToVisible(0) }
            field.stringValue = String(number)
            XCTAssertTrue(field.sendAction(field.action, to: field.target))
            XCTAssertEqual(field.delegate?.control?(field, textView: NSTextView(),
                doCommandBy: #selector(NSResponder.insertNewline(_:))), true)
            let deadline = ContinuousClock.now + .seconds(2)
            repeat {
                try await Task.sleep(for: .milliseconds(5))
                host.layoutSubtreeIfNeeded()
                if table.selectedRow == number - 1, NSLocationInRange(number - 1, table.rows(in: table.visibleRect)) { break }
            } while ContinuousClock.now < deadline
            XCTAssertEqual(table.selectedRow, number - 1)
            XCTAssertTrue(NSLocationInRange(number - 1, table.rows(in: table.visibleRect)), "第 \(number) 页未进入可见范围")
            XCTAssertEqual(field.stringValue, "")
        }
    }

    func testResultsViewFitsCompactWindowWithLongDimensions() async throws {
        let extreme = PDFPageSizeReport.Size(widthTenths: Int.max / 2, heightTenths: Int.max / 3)
        let report = PDFPageSizeReport(pages: [page(1, size: extreme), page(2, size: nil)])
        let (window, host, model) = try await resultsWindow(report)
        XCTAssertLessThanOrEqual(host.bounds.width, 540)
        XCTAssertLessThanOrEqual(host.bounds.height, 460)
        XCTAssertTrue(host.subviews.count > 0)
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        other.close()
        XCTAssertEqual(model.report?.id, report.id)
        window.close()
        XCTAssertNil(model.report)
    }
}
