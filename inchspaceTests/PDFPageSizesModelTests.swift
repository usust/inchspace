import XCTest
@testable import inchspace

@MainActor final class PDFPageSizesModelTests: XCTestCase {
    private let file = URL(fileURLWithPath: "/synthetic/private-file.pdf")

    private func wait(for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testUnknownGeometryIsValidAndErrorsNeverIncludeNamesOrPaths() async throws {
        let report = PDFPageSizeReport(pages: [.init(number: 1, size: nil, mediaSize: nil, rotation: nil, isCropped: false)])
        let model = PDFPageSizesModel(scanner: { url in
            switch url.lastPathComponent {
            case "locked": throw PDFPageSizeScanError.encrypted
            case "failed": throw NSError(domain: "fixture", code: 2, userInfo: [NSLocalizedDescriptionKey: url.path])
            default: return report
            }
        })
        model.load(file)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.report?.id, report.id)
        XCTAssertEqual(model.report?.unknownCount, 1)
        XCTAssertNil(model.errorMessage)
        model.load(file.appending(path: "locked"))
        XCTAssertNil(model.report)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.errorMessage, PDFPageSizeScanError.encrypted.errorDescription)
        model.load(file.appending(path: "failed"))
        XCTAssertNil(model.errorMessage)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.errorMessage, "无法检查这份 PDF，请重新选择。")
        XCTAssertNil(model.report)
        model.leave()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isChoosing)
    }

    @MainActor private final class Reader {
        var calls = 0
        var pending: CheckedContinuation<PDFPageSizeReport, Never>?
        func read() async -> PDFPageSizeReport {
            await withCheckedContinuation { continuation in
                XCTAssertNil(pending)
                pending = continuation
                calls += 1
            }
        }
        func finish() -> UUID {
            let size = PDFPageSizeReport.Size(widthTenths: 2100, heightTenths: 2970)
            let report = PDFPageSizeReport(pages: [.init(number: 1, size: size, mediaSize: size, rotation: 0, isCropped: false)])
            pending?.resume(returning: report)
            pending = nil
            return report.id
        }
    }

    func testReturningToToolWaitsForOldPDFAndCannotReuseItsReport() async throws {
        let reader = Reader()
        let model = PDFPageSizesModel(scanner: { _ in await reader.read() })
        model.load(file)
        try await wait { reader.calls == 1 }
        model.leave()
        XCTAssertFalse(model.isBusy)
        model.load(file)
        await Task.yield()
        XCTAssertEqual(reader.calls, 1)
        let previous = reader.finish()
        try await wait { reader.calls == 2 }
        XCTAssertNil(model.report)
        XCTAssertTrue(model.isBusy)
        let latest = reader.finish()
        try await wait { !model.isBusy }
        XCTAssertNotEqual(previous, latest)
        XCTAssertEqual(model.report?.id, latest)
        model.clear()
        XCTAssertNil(model.report)
        XCTAssertNil(model.errorMessage)
    }
}
