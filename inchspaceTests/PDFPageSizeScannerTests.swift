import CoreGraphics
import Foundation
import XCTest
@testable import inchspace

nonisolated final class PDFPageSizeScannerTests: XCTestCase {
    private typealias Size = PDFPageSizeReport.Size

    private func location() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appending(path: "sensitive-fixture.bin")
    }

    // Emit synthetic page dictionaries directly. Quartz's writer normalizes many
    // of the invalid or inherited fields the reader must distinguish.
    private func pdf(objects: [String]) -> Data {
        var data = Data("%PDF-1.7\n".utf8)
        var offsets = [Int]()
        for (index, object) in objects.enumerated() {
            offsets.append(data.count)
            data.append(contentsOf: "\(index + 1) 0 obj\n\(object)\nendobj\n".utf8)
        }
        let start = data.count
        data.append(contentsOf: "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8)
        for offset in offsets { data.append(contentsOf: String(format: "%010d 00000 n \n", offset).utf8) }
        data.append(contentsOf: "trailer\n<< /Root 1 0 R /Size \(objects.count + 1) >>\nstartxref\n\(start)\n%%EOF\n".utf8)
        return data
    }

    private let catalog = "<< /Type /Catalog /Pages 2 0 R >>"

    private func pdf(_ pages: [String], parent: String = "") -> Data {
        let kids = pages.indices.map { "\($0 + 3) 0 R" }.joined(separator: " ")
        let tree = "<< /Type /Pages /Count \(pages.count) /Kids [\(kids)] \(parent) >>"
        return pdf(objects: [catalog, tree] + pages.map { "<< /Type /Page /Parent 2 0 R \($0) >>" })
    }

    private func inspect(_ data: Data) async throws -> PDFPageSizeReport {
        let url = try location()
        try data.write(to: url)
        return try await PDFPageSizeScanner.inspect(url)
    }

    private func assertRejected(_ url: URL, _ expected: PDFPageSizeScanError,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await PDFPageSizeScanner.inspect(url)
            XCTFail("Unexpected PDF report", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? PDFPageSizeScanError, expected, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("sensitive-fixture"), file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains(url.path), file: file, line: line)
        }
    }

    func testInheritanceUsesNearestEachKeyAndPageLocalUnitOnly() async throws {
        let report = try await inspect(pdf(objects: [
            catalog,
            "<< /Type /Pages /Count 3 /Kids [3 0 R] /MediaBox [0 0 720 1440] /UserUnit 50 /Rotate 90 >>",
            "<< /Type /Pages /Count 3 /Parent 2 0 R /Kids [4 0 R 5 0 R 6 0 R] /CropBox [72 72 648 1368] /Rotate -90 >>",
            "<< /Type /Page /Parent 3 0 R >>",
            "<< /Type /Page /Parent 3 0 R /UserUnit 0.5 /Rotate 360 /CropBox [0 0 720 1440] >>",
            "<< /Type /Page /Parent 3 0 R /UserUnit 2 /Rotate 450 >>"
        ]))
        XCTAssertEqual(report.pages.map(\.rotation), [270, 0, 90])
        XCTAssertEqual(report.pages.map(\.size), [Size(widthTenths: 4572, heightTenths: 2032),
                                                 Size(widthTenths: 1270, heightTenths: 2540),
                                                 Size(widthTenths: 9144, heightTenths: 4064)])
        XCTAssertEqual(report.pages[0].mediaSize, Size(widthTenths: 5080, heightTenths: 2540))
        XCTAssertEqual(report.pages[1].mediaSize, report.pages[1].size)
        XCTAssertEqual(report.croppedCount, 2)
        XCTAssertEqual(report.unknownCount, 0)
        XCTAssertNil(report.mainSize)
    }

    func testReversedNegativeAndOutlyingCropBoxesUseIntersection() async throws {
        let report = try await inspect(pdf([
            "/CropBox [72 144 -144 -144]", "/CropBox [300 300 -300 -300] /Rotate 180",
            "/CropBox [300 300 400 400]", "/CropBox [144 0 300 100]", ""
        ], parent: "/MediaBox [144 216 -72 -72]"))
        XCTAssertEqual(report.pages[0].size, Size(widthTenths: 508, heightTenths: 762))
        XCTAssertEqual(report.pages[0].mediaSize, Size(widthTenths: 762, heightTenths: 1016))
        XCTAssertEqual(report.pages[1].rotation, 180)
        XCTAssertEqual(report.pages[1].size, report.pages[4].size)
        XCTAssertEqual(report.pages.map(\.isCropped), [true, false, false, false, false])
        XCTAssertEqual(report.croppedCount, 1)
        XCTAssertEqual(report.unknownCount, 2)
        XCTAssertEqual(report.groups.map(\.pageNumbers), [[2, 5], [1]])
        XCTAssertEqual(report.mainSize, report.pages[4].size)
    }

    func testInvalidExplicitGeometryNeverFallsBackOrDiscardsOtherPages() async throws {
        let invalid = [
            "/MediaBox null", "/MediaBox [0 0 0 100]", "/MediaBox [0 0 1]", "/MediaBox [0 0 1 2 3]",
            "/MediaBox [0 false 1 2]", "/MediaBox [0 0 0.001 50]", "/MediaBox 999 0 R", "/CropBox (invalid)",
            "/CropBox [0 0 10 0]", "/CropBox [0 0 12]", "/CropBox null", "/Rotate 45", "/Rotate 90.5",
            "/Rotate (90)", "/Rotate null", "/UserUnit -1", "/UserUnit 0", "/UserUnit null", "/UserUnit true",
            "/UserUnit 9999999999999", "/UserUnit 999999999999999999999999999999999999"
        ]
        let report = try await inspect(pdf([""] + invalid + ["/Rotate 270"],
                                           parent: "/MediaBox [0 0 612 792] /CropBox [0 0 612 792] /Rotate 90"))
        XCTAssertEqual(report.pages.count, invalid.count + 2)
        XCTAssertEqual(report.unknownCount, invalid.count)
        for page in report.pages.dropFirst().dropLast() {
            XCTAssertNil(page.size, invalid[page.number - 2])
            XCTAssertNil(page.mediaSize)
            XCTAssertNil(page.rotation)
            XCTAssertFalse(page.isCropped)
        }
        XCTAssertEqual(report.mainSize?.paper, "Letter")
        XCTAssertEqual(report.groups.first?.pageNumbers, [1, invalid.count + 2])
    }

    func testMissingMediaBoxAndCyclicOrMalformedParentsAreUnknown() async throws {
        let report = try await inspect(pdf(objects: [
            catalog,
            "<< /Type /Pages /Count 3 /Kids [3 0 R 4 0 R 5 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /CropBox [0 0 612 792] >>",
            "<< /Type /Page /Parent 4 0 R /MediaBox [0 0 612 792] >>",
            "<< /Type /Page /Parent false /MediaBox [0 0 612 792] >>"
        ]))
        XCTAssertEqual(report.unknownCount, 3)
        XCTAssertTrue(report.groups.isEmpty)
        XCTAssertNil(report.mainSize)
    }

    func testExtremelyDeepParentLookupIsBounded() async throws {
        // Keep the Kids tree shallow enough for Quartz to open the document.
        var objects = [catalog, "<< /Type /Pages /Count 1 /Kids [3 0 R] /MediaBox [0 0 612 792] >>",
                       "<< /Type /Page /Parent 4 0 R >>"]
        for number in 4...66 {
            objects.append("<< /Type /Pages /Parent \(number == 66 ? 2 : number + 1) 0 R >>")
        }
        let report = try await inspect(pdf(objects: objects))
        XCTAssertEqual(report.unknownCount, 1)
        XCTAssertNil(report.mainSize)
    }

    func testRoundedSizeGroupsAreDistinctFromPaperNamesAndTiesHaveNoWinner() async throws {
        let a = "/MediaBox [0 0 595.2756 841.8898]"
        let b = "/MediaBox [0 0 595.7 841.89]"
        let report = try await inspect(pdf([a, b, a + " /Rotate 90", "/MediaBox [0 0 595.30 841.9]", b]))
        XCTAssertEqual(report.groups.map(\.pageNumbers), [[1, 4], [2, 5], [3]])
        XCTAssertNil(report.mainSize)
        XCTAssertEqual(report.groups[0].size.label, "210.0 × 297.0 毫米")
        XCTAssertEqual(report.groups[1].size.width, 210.1)
        XCTAssertEqual(report.groups[2].size.height, 210.0)
        XCTAssertEqual(report.groups.map(\.size.orientation), [.portrait, .portrait, .landscape])
        XCTAssertTrue(report.groups.allSatisfy { $0.size.paper == "A4" })
    }

    func testPaperToleranceAppliesToBothSidesInBothDirections() {
        for (name, width, height) in [("A3", 2970, 4200), ("A4", 2100, 2970), ("A5", 1480, 2100),
                                      ("Letter", 2159, 2794), ("Legal", 2159, 3556)] {
            XCTAssertEqual(Size(widthTenths: width + 10, heightTenths: height - 10).paper, name)
            XCTAssertEqual(Size(widthTenths: height + 10, heightTenths: width - 10).paper, name)
            XCTAssertNil(Size(widthTenths: width + 11, heightTenths: height).paper)
            XCTAssertNil(Size(widthTenths: height - 11, heightTenths: width).paper)
        }
        let square = Size(widthTenths: 2000, heightTenths: 2000)
        XCTAssertNil(square.paper)
        XCTAssertEqual(square.orientation, .square)
    }

    func testPrivateDocumentDetailsNeverEnterReportAndBytesAreUnchanged() async throws {
        let url = try location()
        let content = "BT (fixture-body) Tj ET"
        let data = pdf(objects: [
            catalog, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Private (fixture-note) >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
        ])
        try data.write(to: url)
        let first = try await PDFPageSizeScanner.inspect(url)
        let second = try await PDFPageSizeScanner.inspect(url)
        XCTAssertEqual(first.mainSize?.paper, "Letter")
        XCTAssertNotEqual(first.id, second.id)
        for text in ["fixture-body", "fixture-note", "sensitive-fixture", url.path] {
            XCTAssertFalse(String(reflecting: first).contains(text))
        }
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testRejectsEncryptedDocumentsEvenIfTheyOpenWithoutAPrompt() async throws {
        let url = try location()
        for requiresPassword in [false, true] {
            let data = NSMutableData()
            let consumer = try XCTUnwrap(CGDataConsumer(data: data))
            var options = [kCGPDFContextOwnerPassword: "fixture-owner"]
            if requiresPassword { options[kCGPDFContextUserPassword] = "fixture-reader" }
            let writer = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: nil, options as CFDictionary))
            writer.beginPDFPage(nil)
            writer.endPDFPage()
            writer.closePDF()
            try (data as Data).write(to: url)
            await assertRejected(url, .encrypted)
        }
    }

    func testRejectsTruncationUnrelatedFormatsAndInvalidPageCounts() async throws {
        let url = try location()
        let valid = pdf(["/MediaBox [0 0 612 792]"])
        for data in [Data(), Data("unrelated".utf8), Data(valid.dropFirst()), Data(valid.dropLast(2)),
                     Data(valid.dropLast(20))] {
            try data.write(to: url)
            await assertRejected(url, .format)
        }
        // Quartz may reject a zero-page document at creation, before exposing a count.
        try pdf([]).write(to: url)
        do {
            _ = try await PDFPageSizeScanner.inspect(url)
            XCTFail("Unexpected empty report")
        } catch let error as PDFPageSizeScanError {
            XCTAssertTrue(error == .format || error == .pageCount)
        }
        try pdf(Array(repeating: "", count: 2_001), parent: "/MediaBox [0 0 612 792]").write(to: url)
        await assertRejected(url, .pageCount)
        let report = try await inspect(pdf(Array(repeating: "", count: 2_000), parent: "/MediaBox [0 0 612 792]"))
        XCTAssertEqual(report.groups.first?.pageNumbers, Array(1...2_000))
        XCTAssertEqual(report.mainSize?.paper, "Letter")
    }

    func testOnlyBoundedLocalRegularFilesAreAccepted() async throws {
        let url = try location()
        try pdf(["/MediaBox [0 0 72 72]"]).write(to: url)
        let folder = url.deletingLastPathComponent()
        let link = folder.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/sensitive-fixture.pdf"))
        for item in [folder, link, remote] { await assertRejected(item, .localFile) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: (64 << 20) + 1)
        try handle.close()
        await assertRejected(url, .oversized)
    }

    func testCancellationPrecedesOpeningTheDocument() async throws {
        let url = try location()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PDFPageSizeScanner.inspect(url)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled scan returned a report")
        } catch is CancellationError {}
    }
}
