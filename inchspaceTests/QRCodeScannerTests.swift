import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import inchspace

@MainActor
final class QRCodeScannerTests: XCTestCase {
    private nonisolated static let context = CIContext(options: [.useSoftwareRenderer: true])

    private func directory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func grid(_ payloads: [String]) throws -> CIImage {
        var canvas = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 1200, height: 800))
        for (index, payload) in payloads.enumerated() {
            let qr = CIFilter.qrCodeGenerator()
            qr.message = Data(payload.utf8)
            qr.correctionLevel = "M"
            let code = try XCTUnwrap(qr.outputImage).transformed(by: .init(scaleX: 9, y: 9))
            let x = CGFloat(300 + index % 2 * 600) - code.extent.midX
            let y = CGFloat(600 - index / 2 * 400) - code.extent.midY
            canvas = code.transformed(by: .init(translationX: x.rounded(), y: y.rounded())).composited(over: canvas)
        }
        return canvas
    }

    // ImageIO may synchronously wait for the HEIC encoder. Keep fixture creation off the main actor.
    @concurrent private static func encoded(_ image: CIImage, as type: UTType = .png,
                                             orientation: Int = 1, frames: Int = 1) async throws -> Data {
        // Invert the EXIF transform before encoding, so every file should display the same upright grid.
        let inverse = orientation == 6 ? 8 : orientation == 8 ? 6 : orientation
        let raw = image.oriented(forExifOrientation: Int32(inverse))
        let pixels = try XCTUnwrap(context.createCGImage(raw, from: raw.extent))
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString, frames, nil))
        let metadata: [CFString: Any] = [kCGImagePropertyOrientation: orientation,
                                         kCGImageDestinationLossyCompressionQuality: 0.96]
        for _ in 0..<frames { CGImageDestinationAddImage(destination, pixels, metadata as CFDictionary) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func assertRejected(_ url: URL, _ expected: QRCodeScanError, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await QRCodeScanner.scan(url)
            XCTFail("Unexpected scan result", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? QRCodeScanError, expected, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("sensitive-fixture"), file: file, line: line)
        }
    }

    func testVisionPreservesDuplicateLocationsAndPositionsForAllExifDirections() async throws {
        let payloads = ["本机测试一二三", "0123456789012345", "https://example.invalid/fixture", "0123456789012345"]
        let image = try grid(payloads)
        let url = try directory().appending(path: "合成 #1 %25.jpg")
        for orientation in 1...8 {
            let data = try await Self.encoded(image, as: .jpeg, orientation: orientation)
            try data.write(to: url)
            let scan = try await QRCodeScanner.scan(url)
            XCTAssertEqual(scan.image.width, 1200)
            XCTAssertEqual(scan.image.height, 800)
            XCTAssertEqual(scan.codes.map(\.id), [1, 2, 3, 4])
            XCTAssertEqual(scan.codes.map(\.text), payloads, "EXIF \(orientation)")
            for (index, code) in scan.codes.enumerated() {
                XCTAssertEqual(code.bounds.midX, index.isMultiple(of: 2) ? 0.25 : 0.75, accuracy: 0.015)
                XCTAssertEqual(code.bounds.midY, index < 2 ? 0.25 : 0.75, accuracy: 0.015)
            }
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testPngAndHeicUseContentTypeAndKeepPayloadWhitespace() async throws {
        let payloads = ["  leading and trailing  ", "   ", "\n", "first\r\nsecond"]
        let image = try grid(payloads)
        let url = try directory().appending(path: "fixture.bin")
        for type: UTType in [.png, .heic] {
            try await Self.encoded(image, as: type, orientation: 7).write(to: url)
            let scan = try await QRCodeScanner.scan(url)
            XCTAssertEqual(scan.image.width, 1200)
            XCTAssertEqual(scan.image.height, 800)
            XCTAssertEqual(scan.codes.map { $0.text.map { Data($0.utf8) } }, payloads.map { Data($0.utf8) })
        }
    }

    func testEmptyImageAndThumbnailBound() async throws {
        let url = try directory().appending(path: "blank.png")
        let blank = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 8192, height: 1024))
        try await Self.encoded(blank).write(to: url)
        let scan = try await QRCodeScanner.scan(url)
        XCTAssertEqual(scan.image.width, 4096)
        XCTAssertEqual(scan.image.height, 512)
        XCTAssertTrue(scan.codes.isEmpty)
    }

    func testOrderingToleratesRowJitterClipsBoundsAndPreservesUndecodablePositions() throws {
        let samples: [(CGRect, String?)] = [
            (CGRect(x: 0.45, y: 0.10, width: 0.2, height: 0.2), nil),
            (CGRect(x: 0.5, y: 0.56, width: 0.2, height: 0.2), "\n"),
            (CGRect(x: -0.04, y: 0.12, width: 0.2, height: 0.2), ""),
            (CGRect(x: 0.15, y: 0.58, width: 0.2, height: 0.2), " \t "),
            (CGRect(x: 0.9, y: 0.10, width: 0.2, height: 0.2), "A"),
            (CGRect(x: 1.1, y: 0.5, width: 0.2, height: 0.2), "outside"),
            (.zero, "empty"), (.null, "null"), (CGRect(x: CGFloat.nan, y: 0.1, width: 0.1, height: 0.1), "invalid")
        ]
        for batch in [samples, Array(samples.reversed())] {
            let codes = try QRCodeScanner.detections(batch)
            XCTAssertEqual(codes.map(\.id), [1, 2, 3, 4, 5])
            XCTAssertEqual(codes.map(\.text), [nil, nil, "A", " \t ", "\n"])
            XCTAssertTrue(codes.allSatisfy { CGRect(x: 0, y: 0, width: 1, height: 1).contains($0.bounds) })
        }
    }

    func testCountLimitRejectsEntireBatchWithoutReadingPayloads() throws {
        let sample: (CGRect, String?) = (CGRect(x: 0.45, y: 0.10, width: 0.2, height: 0.2), "A")
        XCTAssertEqual(try QRCodeScanner.detections(Array(repeating: sample, count: 256)).count, 256)
        var reads = 0
        let oversized = (0..<257).lazy.map { _ in reads += 1; return sample }
        XCTAssertThrowsError(try QRCodeScanner.detections(oversized)) {
            XCTAssertEqual($0 as? QRCodeScanError, .tooManyCodes)
        }
        XCTAssertEqual(reads, 0)
    }

    func testRejectsNonlocalAmbiguousAndNonregularFiles() async throws {
        let root = try directory()
        let url = root.appending(path: "sensitive-fixture.png")
        try await Self.encoded(grid([])).write(to: url)
        let link = root.appending(path: "link.png")
        let linkDirectory = root.appending(path: "alias")
        let pipe = root.appending(path: "pipe.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        try FileManager.default.createSymbolicLink(at: linkDirectory, withDestinationURL: root)
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let placeholder = root.appending(path: ".sensitive-fixture.icloud")
        try FileManager.default.copyItem(at: url, to: placeholder)
        for item in [root, link, linkDirectory.appending(path: url.lastPathComponent), pipe, placeholder] {
            await assertRejected(item, .localFile)
        }
        for raw in ["https://example.invalid/sensitive-fixture.png", "file://example.invalid/sensitive-fixture.png",
                    url.absoluteString + "%00.png", url.absoluteString + "?name=copy", url.absoluteString + "#fragment",
                    root.absoluteString + "%2Fsensitive-fixture.png", root.absoluteString + "%2E/sensitive-fixture.png"] {
            await assertRejected(try XCTUnwrap(URL(string: raw)), .localFile)
        }
    }

    func testRejectsEmptyInvalidUnsupportedAndMultiframeContents() async throws {
        let url = try directory().appending(path: "sensitive-fixture.png")
        let blank = try grid([])
        for data in [Data(), Data("sensitive-fixture".utf8), try await Self.encoded(blank, as: .tiff)] {
            try data.write(to: url)
            await assertRejected(url, .format)
        }
        try await Self.encoded(blank, frames: 2).write(to: url)
        await assertRejected(url, .multipleFrames)
    }

    func testRejectsOversizedFilesAndDimensions() async throws {
        let url = try directory().appending(path: "sensitive-fixture.png")
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: (64 << 20) + 1)
        try file.close()
        await assertRejected(url, .oversized)
        for (width, height) in [(16_001, 16), (16, 16_001), (6000, 4001)] {
            let stride = (width + 7) / 8
            let provider = try XCTUnwrap(CGDataProvider(data: Data(count: stride * height) as CFData))
            let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1,
                                              bytesPerRow: stride, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            await assertRejected(url, .dimensions)
        }
    }

    func testCancellationPrecedesReadingOrValidatingTheSelection() async throws {
        let url = try directory().appending(path: "missing.png")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await QRCodeScanner.scan(url)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled scan returned a result")
        } catch is CancellationError {}
    }
}
