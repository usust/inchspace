import XCTest
@testable import inchspace

final class ReportArtifactTests: XCTestCase {
    func testDirectorySummaryNeverContainsSelectedPaths() async throws {
        let secretA = Data("/private/company/secret-a.txt".utf8)
        let secretB = Data("/private/company/secret-b.txt".utf8)
        let snapshots = DirectoryComparison.Snapshots(
            a: [secretA: .file(bytes: 100, seconds: 1, nanoseconds: 0)],
            b: [secretB: .file(bytes: 250, seconds: 2, nanoseconds: 0)]
        )
        let report = try await DirectoryComparison.Report.compare(snapshots)
        let artifact = LocalReportArtifact.directoryComparison(report)

        XCTAssertTrue(artifact.plainText.contains("差异：2 项"))
        XCTAssertFalse(artifact.plainText.contains("/private"))
        XCTAssertFalse(artifact.plainText.contains("secret-a"))
        XCTAssertEqual(artifact.fields.count, 7)
    }

    func testEncodingAndMetadataSummariesExcludeSourceData() {
        let encoding = LocalReportArtifact.fileEncoding(
            FileEncodingReport(byteCount: 12, bom: nil, isASCII: false, zeroByteCount: 1,
                               firstZeroByte: 4, firstInvalidByte: 5, nullScalarCount: 1)
        )
        XCTAssertTrue(encoding.plainText.contains("第 5 字节"))
        XCTAssertFalse(encoding.plainText.contains("正文"))

        let metadata = ImageMetadataReport(
            format: .jpeg,
            width: 1200,
            height: 800,
            byteCount: 4096,
            statuses: [.location: .found, .device: .notFound]
        )
        let artifact = LocalReportArtifact.imageMetadata(metadata)
        XCTAssertTrue(artifact.plainText.contains("定位：已发现"))
        XCTAssertFalse(artifact.plainText.contains("latitude"))
    }

    func testPDFSummaryContainsOnlyGeometryAggregates() {
        let a4 = PDFPageSizeReport.Size(widthTenths: 2100, heightTenths: 2970)
        let letter = PDFPageSizeReport.Size(widthTenths: 2159, heightTenths: 2794)
        let report = PDFPageSizeReport(pages: [
            .init(number: 1, size: a4, mediaSize: a4, rotation: 0, isCropped: false),
            .init(number: 2, size: a4, mediaSize: a4, rotation: 0, isCropped: true),
            .init(number: 3, size: letter, mediaSize: letter, rotation: 0, isCropped: false),
            .init(number: 4, size: nil, mediaSize: nil, rotation: nil, isCropped: false)
        ])

        let artifact = LocalReportArtifact.pdfPageSizes(report)

        XCTAssertTrue(artifact.plainText.contains("页数：4"))
        XCTAssertTrue(artifact.plainText.contains("规格种类：2"))
        XCTAssertTrue(artifact.plainText.contains("已裁切：1 页"))
        XCTAssertTrue(artifact.plainText.contains("无法判定：1 页"))
        XCTAssertFalse(artifact.plainText.contains("Document"))
        XCTAssertFalse(artifact.plainText.contains(".pdf"))
    }
}
