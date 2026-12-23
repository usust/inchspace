import Foundation

/// Locations are one-based offsets in the original file, including any BOM.
/// Neither the file URL nor the bytes or decoded text belong in this report.
nonisolated struct FileEncodingReport: Equatable, Sendable {
    enum BOM: String, Sendable {
        case utf8 = "UTF-8"
        case utf16LE = "UTF-16 LE", utf16BE = "UTF-16 BE"
        case utf32LE = "UTF-32 LE", utf32BE = "UTF-32 BE"

        var byteCount: Int {
            switch self {
            case .utf8: 3
            case .utf16LE, .utf16BE: 2
            case .utf32LE, .utf32BE: 4
            }
        }

        fileprivate static func detect(in bytes: UnsafeRawBufferPointer) -> Self? {
            // The first two bytes of UTF-32 LE are also the UTF-16 LE mark.
            if bytes.starts(with: [0xFF, 0xFE, 0, 0]) { return .utf32LE }
            if bytes.starts(with: [0, 0, 0xFE, 0xFF]) { return .utf32BE }
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8 }
            if bytes.starts(with: [0xFF, 0xFE]) { return .utf16LE }
            if bytes.starts(with: [0xFE, 0xFF]) { return .utf16BE }
            return nil
        }
    }

    let byteCount: Int
    let bom: BOM?
    let isASCII: Bool
    let zeroByteCount: Int
    let firstZeroByte: Int?
    let firstInvalidByte: Int?
    /// Invalid input has no decoded statistics, even for the valid prefix.
    let nullScalarCount: Int?
}

nonisolated enum FileEncodingScanner {
    static let byteLimit = 4 << 20

    @concurrent static func inspect(_ url: URL) async throws -> FileEncodingReport {
        try analyze(LocalFileSnapshot.read(url, maximumSize: byteLimit))
    }

    static func analyze(_ data: Data) throws -> FileEncodingReport {
        try Task.checkCancellation()
        guard data.count <= byteLimit else { throw LocalFileSnapshot.Failure.oversized }
        return try data.withUnsafeBytes { bytes in
            let bom = FileEncodingReport.BOM.detect(in: bytes)
            var firstZero: Int?, zeroCount = 0, ascii = true
            for index in bytes.indices {
                if index.isMultiple(of: 16_384) { try Task.checkCancellation() }
                let byte = bytes[index]
                if byte > 0x7F { ascii = false }
                if byte == 0 {
                    if firstZero == nil { firstZero = index + 1 }
                    zeroCount += 1
                }
            }

            let result: Validation
            switch bom {
            case nil where ascii:
                result = (nil, zeroCount)
            case nil, .utf8:
                result = try validate(UTF8.self, bytes: bytes, offset: bom?.byteCount ?? 0, littleEndian: true)
            case .utf16LE, .utf16BE:
                result = try validate(UTF16.self, bytes: bytes, offset: 2, littleEndian: bom == .utf16LE)
            case .utf32LE, .utf32BE:
                result = try validate(UTF32.self, bytes: bytes, offset: 4, littleEndian: bom == .utf32LE)
            }
            try Task.checkCancellation()
            return FileEncodingReport(byteCount: bytes.count, bom: bom, isASCII: ascii,
                                      zeroByteCount: zeroCount, firstZeroByte: firstZero,
                                      firstInvalidByte: result.invalidByte, nullScalarCount: result.nullCount)
        }
    }

    private typealias Validation = (invalidByte: Int?, nullCount: Int?)

    /// Decode one scalar at a time without repairing malformed input. Count
    /// consumed units explicitly because a parser may read ahead before an error.
    private static func validate<Encoding: Unicode.Encoding>(
        _ encoding: Encoding.Type, bytes: UnsafeRawBufferPointer, offset: Int, littleEndian: Bool
    ) throws -> Validation where Encoding.CodeUnit: FixedWidthInteger {
        let width = MemoryLayout<Encoding.CodeUnit>.size
        let fullUnits = (bytes.count - offset) / width
        var units = (0..<fullUnits).lazy.map { index in
            let unit = bytes.loadUnaligned(fromByteOffset: offset + index * width, as: Encoding.CodeUnit.self)
            return littleEndian ? Encoding.CodeUnit(littleEndian: unit) : Encoding.CodeUnit(bigEndian: unit)
        }.makeIterator()
        var parser = Encoding.ForwardParser()
        var position = offset, nextCheck = offset, nulls = 0
        while true {
            if position >= nextCheck {
                try Task.checkCancellation()
                nextCheck = position + 16_384
            }
            switch parser.parseScalar(from: &units) {
            case .valid(let scalar):
                if Encoding.decode(scalar).value == 0 { nulls += 1 }
                position += scalar.count * width
            case .error:
                return (position + 1, nil)
            case .emptyInput:
                // The last one to three bytes may be a partial code unit.
                return position == bytes.count ? (nil, nulls) : (position + 1, nil)
            }
        }
    }
}
