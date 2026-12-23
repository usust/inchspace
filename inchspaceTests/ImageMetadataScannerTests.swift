import CoreGraphics
import Darwin
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import inchspace

nonisolated final class ImageMetadataScannerTests: XCTestCase {
    private typealias Category = ImageMetadataReport.Category

    private func location() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        // Deliberately not an image extension. Only the bytes should determine the format.
        return folder.appending(path: "sensitive-fixture.bin")
    }

    private func encoded(_ type: UTType, orientation: Int = 1, tagged: Bool = false, frames: Int = 1,
                         iptc: [CFString: Any]? = nil) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString, frames, nil))
        var properties: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
        properties[kCGImagePropertyIPTCDictionary] = iptc
        if tagged {
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFMake: "fixture-device",
                                                          kCGImagePropertyTIFFArtist: "fixture-artist"]
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: "2025:10:11 20:10:00",
                                                          kCGImagePropertyExifUserComment: "fixture-comment"]
            properties[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: 0.0, kCGImagePropertyGPSLatitudeRef: "N",
                                                         kCGImagePropertyGPSLongitude: 0.0, kCGImagePropertyGPSLongitudeRef: "W"] as [CFString: Any]
        }
        for _ in 0..<frames { CGImageDestinationAddImage(destination, image, properties as CFDictionary) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func assertRejected(_ url: URL, _ expected: ImageMetadataScanError,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await ImageMetadataScanner.inspect(url)
            XCTFail("Unexpected metadata report", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ImageMetadataScanError, expected, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("sensitive-fixture"), file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains(url.path), file: file, line: line)
        }
    }

    func testThreeFormatsUseActualBytesAndNeverRetainValuesOrRewriteTheInput() async throws {
        let url = try location()
        let samples: [(UTType, ImageMetadataReport.Format)] = [(.png, .png), (.jpeg, .jpeg), (.heic, .heic)]
        for (type, format) in samples {
            let data = try encoded(type, orientation: 6, tagged: true)
            try data.write(to: url)
            let report = try await ImageMetadataScanner.inspect(url)
            XCTAssertEqual(report.format, format)
            XCTAssertEqual(report.width, 64)
            XCTAssertEqual(report.height, 96)
            XCTAssertEqual(report.byteCount, data.count)
            XCTAssertEqual(report.statuses.count, 5)
            XCTAssertTrue(Category.allCases.allSatisfy { report.status($0) == .found }, "\(format)")
            let rendered = String(reflecting: report)
            for text in [url.path, "sensitive-fixture", "fixture-device", "fixture-artist", "2025:10:11", "fixture-comment"] {
                XCTAssertFalse(rendered.contains(text))
            }
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testUntaggedImagesAndAllExifOrientations() async throws {
        let url = try location()
        for orientation in 1...8 {
            try encoded(.jpeg, orientation: orientation).write(to: url)
            let report = try await ImageMetadataScanner.inspect(url)
            XCTAssertEqual(report.width, orientation < 5 ? 96 : 64)
            XCTAssertEqual(report.height, orientation < 5 ? 64 : 96)
            XCTAssertTrue(Category.allCases.allSatisfy { report.status($0) == .notFound })
        }
    }

    func testGpsVersionOrClockAloneIsNotLocationButZeroCoordinatesAre() {
        var gps: [CFString: Any] = [kCGImagePropertyGPSVersion: [2, 3, 0, 0]]
        var states = ImageMetadataScanner.statuses(in: [kCGImagePropertyGPSDictionary: gps])
        XCTAssertEqual(states[.location], .notFound)
        XCTAssertEqual(states[.dateTime], .notFound)
        gps[kCGImagePropertyGPSTimeStamp] = "00:00:00"
        states = ImageMetadataScanner.statuses(in: [kCGImagePropertyGPSDictionary: gps])
        XCTAssertEqual(states[.location], .notFound)
        XCTAssertEqual(states[.dateTime], .found)
        gps[kCGImagePropertyGPSLatitude] = 0.0
        states = ImageMetadataScanner.statuses(in: [kCGImagePropertyGPSDictionary: gps])
        XCTAssertEqual(states[.location], .found)
    }

    func testApprovedIPTCPNGAndAuxiliaryKeysAreDetectedWithoutInspectingUnknownFields() {
        let states = ImageMetadataScanner.statuses(in: [
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCity: "fixture-city", kCGImagePropertyIPTCByline: ["fixture-artist"]] as [CFString: Any],
            kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: "fixture-note", kCGImagePropertyPNGCreationTime: "fixture-date"],
            kCGImagePropertyExifAuxDictionary: [kCGImagePropertyExifAuxSerialNumber: "fixture-device"]
        ])
        XCTAssertTrue(Category.allCases.allSatisfy { states[$0] == .found })

        let ignored = ImageMetadataScanner.statuses(in: [
            "Unrecognized" as CFString: [kCGImagePropertyGPSLatitude: 12],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifPixelXDimension: 20, kCGImagePropertyExifExposureTime: 5],
            kCGImagePropertyPNGDictionary: ["SecretComment": "fixture-note"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFOrientation: 5]
        ])
        XCTAssertTrue(Category.allCases.allSatisfy { ignored[$0] == .notFound })
    }

    func testEncodedIPTCCreatorContactsAreNotPhotoLocations() async throws {
        let url = try location()
        let contact = [kCGImagePropertyIPTCContactInfoCity: "fixture-contact"]
        for type in [UTType.jpeg, .png, .heic] {
            try encoded(type, iptc: [kCGImagePropertyIPTCCreatorContactInfo: contact]).write(to: url)
            let report = try await ImageMetadataScanner.inspect(url)
            XCTAssertEqual(report.status(.author), .found)
            XCTAssertEqual(report.status(.location), .notFound)
            XCTAssertFalse(String(reflecting: report).contains("fixture-contact"))
        }
        try encoded(.jpeg, iptc: [kCGImagePropertyIPTCContentLocationCode: ["ABC"]]).write(to: url)
        let report = try await ImageMetadataScanner.inspect(url)
        XCTAssertEqual(report.status(.location), .found)
    }

    func testExtendedLocationsAndCreatorContactsOnlyUseKnownFields() {
        func states(_ key: CFString, _ value: Any) -> [Category: ImageMetadataReport.Status] {
            ImageMetadataScanner.statuses(in: [kCGImagePropertyIPTCDictionary: [key: value]])
        }
        let city = [kCGImagePropertyIPTCExtLocationCity: "fixture-city"]
        let unknown = ["Unknown" as CFString: "fixture-unknown"]
        let created = kCGImagePropertyIPTCExtLocationCreated
        let shown = kCGImagePropertyIPTCExtLocationShown
        XCTAssertEqual(states(created, [city])[.location], .found)
        XCTAssertEqual(states(shown, [[kCGImagePropertyIPTCExtLocationGPSLatitude: 0.0]])[.location], .found)
        XCTAssertEqual(states(created, [Any]())[.location], .unknown)
        XCTAssertEqual(states(shown, [unknown])[.location], .unknown)
        XCTAssertEqual(states(shown, Array(repeating: unknown, count: 64) + [city])[.location], .unknown)
        XCTAssertEqual(states(created, [[kCGImagePropertyIPTCExtLocationGPSLatitude: 91]])[.location], .unknown)

        let creator = kCGImagePropertyIPTCCreatorContactInfo
        XCTAssertEqual(states(creator, unknown)[.author], .unknown)
        for key in [kCGImagePropertyIPTCContactInfoAddress, kCGImagePropertyIPTCContactInfoCity,
                    kCGImagePropertyIPTCContactInfoStateProvince, kCGImagePropertyIPTCContactInfoCountry,
                    kCGImagePropertyIPTCContactInfoPostalCode, kCGImagePropertyIPTCContactInfoEmails,
                    kCGImagePropertyIPTCContactInfoPhones, kCGImagePropertyIPTCContactInfoWebURLs] {
            let result = states(creator, [key: "fixture-contact"])
            XCTAssertEqual(result[.author], .found)
            XCTAssertEqual(result[.location], .notFound)
            XCTAssertEqual(states(creator, [key: "\u{200B}"])[.author], .unknown)
        }
    }

    func testGPSReferencesAndOutOfRangeCoordinatesAreInconclusive() {
        let cases: [[CFString: Any]] = [
            [kCGImagePropertyGPSLatitudeRef: "S"], [kCGImagePropertyGPSLongitudeRef: "W"],
            [kCGImagePropertyGPSDestLatitudeRef: "N"], [kCGImagePropertyGPSDestLongitudeRef: "E"],
            [kCGImagePropertyGPSAltitudeRef: 0], [kCGImagePropertyGPSLatitude: 90.001],
            [kCGImagePropertyGPSLongitude: -180.01], [kCGImagePropertyGPSDestLatitude: -91],
            [kCGImagePropertyGPSDestLongitude: 181], [kCGImagePropertyGPSAltitude: Double.infinity]
        ]
        for gps in cases {
            let states = ImageMetadataScanner.statuses(in: [kCGImagePropertyGPSDictionary: gps])
            XCTAssertEqual(states[.location], .unknown)
        }
        let valid: [CFString: Any] = [kCGImagePropertyGPSLatitude: -90, kCGImagePropertyGPSLongitudeRef: "E"]
        XCTAssertEqual(ImageMetadataScanner.statuses(in: [kCGImagePropertyGPSDictionary: valid])[.location], .found)
    }

    func testUnreadableOrBlankFieldsAreUnknownAndPositiveEvidenceWins() {
        let states = ImageMetadataScanner.statuses(in: [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLongitude: Double.nan, kCGImagePropertyGPSLatitude: false] as [CFString: Any],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: NSNull(), kCGImagePropertyExifUserComment: " \t\n"] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: "unexpected",
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCByline: ["", "fixture-artist"]]
        ])
        XCTAssertEqual(states[.location], .unknown)
        XCTAssertEqual(states[.dateTime], .unknown)
        XCTAssertEqual(states[.device], .unknown)
        XCTAssertEqual(states[.description], .unknown)
        XCTAssertEqual(states[.author], .found)
        let partial = ImageMetadataReport(format: .png, width: 1, height: 1, byteCount: 40, statuses: [:])
        XCTAssertEqual(partial.status(.location), .unknown)
    }

    func testRejectsTruncatedJPEGPNGAndHEICDespiteReadableImageIOProperties() async throws {
        let url = try location()
        for type in [UTType.jpeg, .png, .heic] {
            let data = try encoded(type, tagged: true)
            for trim in [1, 12, 40] {
                try data.dropLast(trim).write(to: url)
                await assertRejected(url, .format)
            }
        }
        // Invalid and oversized box lengths must fail before converting a UInt64 to Int.
        for tail in [[UInt8](), Array(repeating: UInt8.max, count: 8), Array(repeating: 0, count: 8)] {
            let data = Data([0, 0, 0, 1] + Array("ftyp".utf8) + tail)
            try data.write(to: url)
            await assertRejected(url, .format)
        }
    }

    func testRejectsNonImagesOtherFormatsAndMultipleFrames() async throws {
        let url = try location()
        for data in [Data(), Data("sensitive-fixture".utf8), try encoded(.tiff)] {
            try data.write(to: url)
            await assertRejected(url, .format)
        }
        try encoded(.png, frames: 2).write(to: url)
        await assertRejected(url, .multipleFrames)
    }

    func testRejectsLinksPlaceholdersNonlocalURLsAndSpecialFiles() async throws {
        let url = try location()
        try encoded(.jpeg).write(to: url)
        let folder = url.deletingLastPathComponent()
        let link = folder.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let pipe = folder.appending(path: "pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let placeholder = folder.appending(path: ".sensitive-fixture.icloud")
        try FileManager.default.copyItem(at: url, to: placeholder)
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/sensitive-fixture.png"))
        let host = try XCTUnwrap(URL(string: "file://example.invalid/sensitive-fixture.png"))
        for item in [folder, link, pipe, placeholder, remote, host] { await assertRejected(item, .localFile) }
    }

    func testRejectsExcessiveFileSizeSidesAndPixelCounts() async throws {
        let url = try location()
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: (64 << 20) + 1)
        try handle.close()
        await assertRejected(url, .oversized)

        for (width, height) in [(16_001, 2), (2, 16_001), (6000, 4001), (6000, 4000)] {
            let stride = (width + 7) / 8
            let provider = try XCTUnwrap(CGDataProvider(data: Data(count: stride * height) as CFData))
            let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1,
                                              bytesPerRow: stride, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(output, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(output))
            if width * height == 24_000_000 {
                let report = try await ImageMetadataScanner.inspect(url)
                XCTAssertEqual(report.width * report.height, 24_000_000)
            } else {
                await assertRejected(url, .dimensions)
            }
        }
    }

    func testCancellationPrecedesLocalFileAccess() async throws {
        let url = try location()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ImageMetadataScanner.inspect(url)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled scan returned a report")
        } catch is CancellationError {}
    }
}
