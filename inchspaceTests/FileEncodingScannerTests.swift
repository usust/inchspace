import Darwin
import Foundation
import XCTest
@testable import inchspace

nonisolated final class FileEncodingScannerTests: XCTestCase {
    private typealias Scanner = FileEncodingScanner
    private typealias BOM = FileEncodingReport.BOM
    private let utf8: [UInt8] = [0xEF, 0xBB, 0xBF]
    private let le16: [UInt8] = [0xFF, 0xFE], be16: [UInt8] = [0xFE, 0xFF]
    private let le32: [UInt8] = [0xFF, 0xFE, 0, 0], be32: [UInt8] = [0, 0, 0xFE, 0xFF]

    private func check(_ bytes: [UInt8], bom: BOM? = nil, nulls: Int = 0, invalid: Int? = nil,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let report = try Scanner.analyze(Data(bytes))
        XCTAssertEqual(report.bom, bom, file: file, line: line)
        XCTAssertEqual(report.byteCount, bytes.count, file: file, line: line)
        XCTAssertEqual(report.isASCII, bytes.allSatisfy { $0 < 128 }, file: file, line: line)
        XCTAssertEqual(report.firstZeroByte, bytes.firstIndex(of: 0).map { $0 + 1 }, file: file, line: line)
        XCTAssertEqual(report.zeroByteCount, bytes.filter { $0 == 0 }.count, file: file, line: line)
        XCTAssertEqual(report.firstInvalidByte, invalid, file: file, line: line)
        XCTAssertEqual(report.nullScalarCount, invalid == nil ? nulls : nil, file: file, line: line)
    }

    func testEmptyASCIIUTF8AndRawZerosWithoutGuessingAnEncoding() throws {
        try check([])
        try check([0], nulls: 1)
        try check(Array("Latin\r\n\t\u{7F}".utf8))
        try check(Array("中文🍎e\u{301}\u{0}\u{FEFF}\u{FFFD}".utf8), nulls: 1)
        // Unmarked UTF-16 and UTF-32 containing ASCII can also be valid UTF-8.
        try check([65, 0, 66, 0], nulls: 2)
        try check([0, 0, 0, 65, 0, 0, 0, 66], nulls: 6)
        try check([0x41, 0, 0x80, 0, 0xFF], invalid: 3)
    }

    func testOnlyTheLongestLeadingBOMSelectsTheValidator() throws {
        try check(utf8, bom: .utf8)
        try check(le16, bom: .utf16LE)
        try check(be16, bom: .utf16BE)
        try check(le32, bom: .utf32LE)
        try check(be32, bom: .utf32BE)
        try check(le32 + [65, 0], bom: .utf32LE, invalid: 5)
        try check(le16 + [0], bom: .utf16LE, invalid: 3)
        try check([0xEF, 0xBB], invalid: 1)
        try check([0, 0, 0xFE], invalid: 3)
        try check([0x41] + utf8 + [0], nulls: 1)
        try check(utf8 + le32, bom: .utf8, invalid: 4)
        try check(utf8 + utf8 + [0], bom: .utf8, nulls: 1)
    }

    func testUTF8RejectsOverlongsSurrogatesAndTruncationAtSequenceStart() throws {
        let badSequences: [[UInt8]] = [
            [0x80], [0xBF], [0xC0, 0x80], [0xC1, 0xBF], [0xC2], [0xC2, 0x41],
            [0xE0, 0x9F, 0xBF], [0xE2, 0x82], [0xE2, 0x82, 0x7F], [0xED, 0xA0, 0x80],
            [0xED, 0xBF, 0xBF], [0xF0, 0x8F, 0xBF, 0xBF], [0xF0, 0x90, 0x80], [0xF0, 0x90, 0x80, 0x40],
            [0xF4, 0x90, 0x80, 0x80], [0xF5, 0x80, 0x80, 0x80], [0xFE], [0xFF]
        ]
        for bytes in badSequences {
            try check([0, 65] + bytes, invalid: 3)
            try check(utf8 + [0xC2, 0x80] + bytes, bom: .utf8, invalid: 6)
        }
        try check([0xC2, 0x80, 0xDF, 0xBF, 0xE0, 0xA0, 0x80, 0xED, 0x9F, 0xBF,
                   0xEE, 0x80, 0x80, 0xEF, 0xBF, 0xBF, 0xF0, 0x90, 0x80, 0x80, 0xF4, 0x8F, 0xBF, 0xBF])
    }

    func testBothUTF16ByteOrdersDistinguishZeroBytesAndNullScalars() throws {
        for little in [true, false] {
            let mark = little ? le16 : be16
            let bom: BOM = little ? .utf16LE : .utf16BE
            func bytes(_ units: [UInt16]) -> [UInt8] {
                let ordered = units.map { little ? $0.littleEndian : $0.bigEndian }
                return mark + ordered.withUnsafeBytes { Array($0) }
            }
            try check(bytes([65, 0, 0xD800, 0xDC00, 0xDBFF, 0xDFFF, 0xFEFF, 0xFFFD, 0]), bom: bom, nulls: 2)
            try check(bytes([65, 0xD7FF, 0xE000, 0xFFFF]), bom: bom)
            try check(bytes([65, 0xD800, 65, 0]), bom: bom, invalid: 5)
            try check(bytes([0xDFFF, 0]), bom: bom, invalid: 3)
            try check(bytes([0xDBFF]), bom: bom, invalid: 3)
            try check(bytes([0xD800]) + [0], bom: bom, invalid: 3)
            try check(bytes([65, 0]) + [0], bom: bom, invalid: 7)
        }
    }

    func testBothUTF32ByteOrdersRejectInvalidScalarsAndIncompleteUnits() throws {
        for little in [true, false] {
            let mark = little ? le32 : be32
            let bom: BOM = little ? .utf32LE : .utf32BE
            func bytes(_ units: [UInt32]) -> [UInt8] {
                let ordered = units.map { little ? $0.littleEndian : $0.bigEndian }
                return mark + ordered.withUnsafeBytes { Array($0) }
            }
            try check(bytes([65, 0, 0xD7FF, 0xE000, 0xFFFF, 0x10000, 0x10FFFF, 0]), bom: bom, nulls: 2)
            for invalid: UInt32 in [0xD800, 0xDFFF, 0x110000, UInt32.max] {
                try check(bytes([65, invalid, 0]), bom: bom, invalid: 9)
            }
            for length in 1...3 {
                try check(bytes([65, 0]) + Array(repeating: 0, count: length), bom: bom, invalid: 13)
            }
        }
    }

    func testPositionsAreRelativeToTheFileEvenForNonzeroDataStartIndexes() throws {
        let bytes = Data([0x61, 0x62, 0x63] + utf8 + [0, 0xF0, 0x80, 0, 0])
        let report = try Scanner.analyze(bytes.dropFirst(3))
        XCTAssertEqual(report.byteCount, 8)
        XCTAssertEqual(report.bom, .utf8)
        XCTAssertEqual(report.firstZeroByte, 4)
        XCTAssertEqual(report.firstInvalidByte, 5)
        XCTAssertEqual(report.zeroByteCount, 3)
        XCTAssertNil(report.nullScalarCount)
    }

    private func location() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appending(path: "private-fixture.csv")
    }

    private func reject(_ url: URL, _ failure: LocalFileSnapshot.Failure = .localFile,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Scanner.inspect(url)
            XCTFail("Unexpected report", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? LocalFileSnapshot.Failure, failure, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("private-fixture"), file: file, line: line)
        }
    }

    func testReadsOnlyRegularLocalFilesAndPreservesBytesWithoutExposingContent() async throws {
        let file = try location()
        let bytes = Data(utf8 + Array("sensitive-body\u{0}".utf8) + [0x80, 0])
        try bytes.write(to: file)
        let report = try await Scanner.inspect(file)
        XCTAssertEqual(report, try Scanner.analyze(bytes))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertFalse(String(reflecting: report).contains("sensitive-body"))
        XCTAssertFalse(String(reflecting: report).contains("private-fixture"))
        let folder = file.deletingLastPathComponent()
        let link = folder.appending(path: "alias"), pipe = folder.appending(path: "pipe")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let placeholder = folder.appending(path: ".private-fixture.icloud")
        try bytes.write(to: placeholder)
        for url in [link, pipe, placeholder, folder, try XCTUnwrap(URL(string: "https://example.invalid/private-fixture")),
                    try XCTUnwrap(URL(string: "file://example.invalid/private-fixture"))] {
            await reject(url)
        }
    }

    func testEmptyFileAndFourMiBInclusiveLimit() async throws {
        let file = try location()
        try Data().write(to: file)
        let empty = try await Scanner.inspect(file)
        XCTAssertEqual(empty, try Scanner.analyze(Data()))
        let limit = 4 << 20
        XCTAssertEqual(Scanner.byteLimit, limit)
        var data = Data(repeating: 0, count: limit)
        try data.write(to: file)
        let report = try await Scanner.inspect(file)
        XCTAssertEqual(report.byteCount, limit)
        XCTAssertEqual(report.zeroByteCount, limit)
        XCTAssertEqual(report.firstZeroByte, 1)
        XCTAssertEqual(report.nullScalarCount, limit)
        XCTAssertNil(report.firstInvalidByte)
        data.append(0)
        try data.write(to: file)
        await reject(file, .oversized)
        XCTAssertThrowsError(try Scanner.analyze(data)) { error in
            XCTAssertEqual(error as? LocalFileSnapshot.Failure, .oversized)
        }
    }

    func testCancellationPrecedesEvenEmptyDataAndUnavailableFile() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertThrowsError(try Scanner.analyze(Data())) { XCTAssertTrue($0 is CancellationError) }
            return try await Scanner.inspect(URL(fileURLWithPath: "/inert-encoding-fixture"))
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled scan produced a report")
        } catch is CancellationError {}
    }
}
