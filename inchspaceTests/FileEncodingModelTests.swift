import XCTest
@testable import inchspace

@MainActor final class FileEncodingModelTests: XCTestCase {
    private let file = URL(fileURLWithPath: "/synthetic/private-sample")

    private func wait(for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testExtensionlessFileAndUndeterminedEncodingAreBothValidReports() async throws {
        let text = try FileEncodingScanner.analyze(Data("private-body".utf8))
        let unknown = try FileEncodingScanner.analyze(Data([0, 0xFF]))
        let model = FileEncodingModel { url in
            url.pathExtension.isEmpty ? text : unknown
        }
        XCTAssertFalse(model.isChoosing)
        XCTAssertFalse(model.isBusy)
        XCTAssertNil(model.report)
        model.load(file)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.report, text)
        XCTAssertNil(model.errorMessage)
        let description = String(reflecting: try XCTUnwrap(model.report))
        XCTAssertFalse(description.contains("private-body"))
        XCTAssertFalse(description.contains(file.lastPathComponent))
        model.load(file.appendingPathExtension("txt"))
        XCTAssertNil(model.report)
        XCTAssertTrue(model.isBusy)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.report, unknown)
        XCTAssertEqual(model.report?.firstInvalidByte, 2)
        XCTAssertNil(model.report?.nullScalarCount)
        XCTAssertNil(model.errorMessage)
        model.leave()
        XCTAssertNil(model.report)
        XCTAssertNil(model.errorMessage)
    }

    func testPermissionChangeAndSizeFailuresAreActionableAndUntrustedErrorsAreRedacted() async throws {
        let model = FileEncodingModel { url in
            switch url.lastPathComponent {
            case "local": throw LocalFileSnapshot.Failure.localFile
            case "permission": throw LocalFileSnapshot.Failure.read
            case "changed": throw LocalFileSnapshot.Failure.changed
            case "size": throw LocalFileSnapshot.Failure.oversized
            case "framework":
                throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue,
                              userInfo: [NSFilePathErrorKey: url.path, NSLocalizedDescriptionKey: "private-body 0xFF"])
            case "cancelled": throw CancellationError()
            default: return try FileEncodingScanner.analyze(Data())
            }
        }
        model.load(file)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.report?.byteCount, 0)
        for (key, expected) in [("local", "本机"), ("permission", "访问权限"), ("changed", "变化"),
                                ("size", "4 MiB"), ("framework", "无法检查文件编码")] {
            model.load(file.appending(path: key))
            XCTAssertNil(model.report)
            XCTAssertNil(model.errorMessage)
            try await wait { !model.isBusy }
            let message = try XCTUnwrap(model.errorMessage)
            XCTAssertTrue(message.contains(expected))
            XCTAssertFalse(message.contains("private"))
            XCTAssertFalse(message.contains("0xFF"))
            XCTAssertFalse(message.contains("synthetic"))
            XCTAssertNil(model.report)
        }
        model.load(file.appending(path: "cancelled"))
        try await wait { !model.isBusy }
        XCTAssertNil(model.report)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor private final class Reader {
        private(set) var calls: [URL] = []
        private var pending: CheckedContinuation<FileEncodingReport, Error>?

        func scan(_ url: URL) async throws -> FileEncodingReport {
            try await withCheckedThrowingContinuation { continuation in
                XCTAssertNil(pending, "Previous file must be released before starting the next scan")
                calls.append(url)
                pending = continuation
            }
        }

        func finish(_ result: Result<FileEncodingReport, Error>) {
            pending?.resume(with: result)
            pending = nil
        }
    }

    func testReplacementSkipsCancelledScansAndRejectsLateSuccessOrFailureAfterLeave() async throws {
        let reader = Reader()
        let original = try FileEncodingScanner.analyze(Data([0xFF]))
        let latest = try FileEncodingScanner.analyze(Data([0xFE, 0xFF, 0, 0x41]))
        let second = file.appendingPathExtension("second")
        let third = file.appendingPathExtension("third")
        let model = FileEncodingModel { try await reader.scan($0) }
        XCTAssertTrue(reader.calls.isEmpty)
        model.load(file)
        try await wait { reader.calls.count == 1 }
        model.clear()
        XCTAssertFalse(model.isBusy)
        model.load(file.appendingPathExtension("superseded"))
        model.load(second)
        await Task.yield()
        XCTAssertEqual(reader.calls, [file])
        reader.finish(.success(original))
        try await wait { reader.calls.count == 2 }
        XCTAssertEqual(reader.calls, [file, second])
        XCTAssertNil(model.report)
        XCTAssertTrue(model.isBusy)
        model.leave()
        XCTAssertFalse(model.isBusy)
        model.load(third)
        reader.finish(.failure(LocalFileSnapshot.Failure.changed))
        try await wait { reader.calls.count == 3 }
        XCTAssertEqual(reader.calls, [file, second, third])
        XCTAssertTrue(model.isBusy)
        XCTAssertNil(model.errorMessage)
        reader.finish(.success(latest))
        try await wait { !model.isBusy }
        XCTAssertEqual(model.report, latest)
        XCTAssertNil(model.errorMessage)
        model.clear()
        XCTAssertNil(model.report)
        XCTAssertFalse(model.isChoosing)
    }
}
